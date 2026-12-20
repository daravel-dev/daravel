import 'dart:io' show zlib;
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_medialibrary/daravel_medialibrary.dart';
// The walk the conversion follows before decoding; not exported.
import 'package:daravel_medialibrary/src/jpeg_walk.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

import 'conversion_limits_test.dart' show sharedTiff, tiffPage, webpWith;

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

  group('JPEG EXIF, read as package:image reads it', () {
    final share = isA<ImageTooLargeException>().having(
      (e) => e.message,
      'message',
      contains('share'),
    );
    final entries = isA<ImageTooLargeException>().having(
      (e) => e.message,
      'message',
      contains('directory entries'),
    );
    Duration timed(void Function() body) {
      final watch = Stopwatch()..start();
      body();
      return watch.elapsed;
    }

    /// [app1s] after the start of a grey progressive 64 x 64 JPEG, and
    /// [after] after its end.
    Uint8List jpeg(List<List<int>> app1s, {List<int> after = const []}) {
      final body = _progressiveJpeg(64, 64, 2);
      return Uint8List.fromList([
        ...body.sublist(0, 2),
        for (final app1 in app1s) ...app1,
        ...body.sublist(2),
        ...after,
      ]);
    }

    /// The same JPEG as the one tile of a 64 x 64 TIFF.
    Uint8List tiled(List<List<int>> app1s, {List<int> after = const []}) =>
        _jpegTiff(
          64,
          64,
          [jpeg(app1s, after: after)],
          tileWidth: 64,
          tileHeight: 64,
        );

    test('a phone\'s EXIF, with its GPS and interoperability directories, a '
        'maker note and a thumbnail, converts', () {
      final exif = _app1(_phoneExif());
      expect(convert(jpeg([exif]), {}), converted);
      expect(convert(tiled([exif]), {}), converted);
      final decoded = img.decodeJpg(jpeg([exif]))!;
      expect(decoded.exif.gpsIfd.data, isNotEmpty);
      expect(decoded.exif.exifIfd.data, isNotEmpty);
    });

    test('the EXIF, GPS and interoperability directories are read to the '
        'end of the bytes, and again from every later APP1 of EXIF, which '
        'reads the directories of the earlier ones from its own start', () {
      // A directory pointing its EXIF directory 8 KB on, into `FF` bytes
      // after the end of image: the reader reads some 60 000 entries of an
      // unknown type there, 8 bytes each, to the end of the bytes, within
      // the limit. An APP1 of a TIFF header alone reads them again, from
      // its own start.
      final ifd = _ifd([(0x8769, 4, 1, _le32(8192))]);
      final first = _app1([..._tiffHeader(8), ...ifd]);
      final header = _app1(_tiffHeader(0));
      final after = List.filled(_ffEnough, 0xFF);
      expect(convert(jpeg([first], after: after), {}), converted);
      expect(convert(jpeg([first, header], after: after), {}), entries);
      expect(convert(tiled([first, header], after: after), {}), entries);
      // An APP1 whose header is not one reads none again.
      final none = _app1(const [0x49, 0x49, 43, 0, 0, 0, 0, 0]);
      expect(convert(jpeg([first, none], after: after), {}), converted);
    });

    test('an APP1 shorter than its EXIF header reads the header after it, '
        'and the directories of the earlier ones again', () {
      final ifd = _ifd([(0x8769, 4, 1, _le32(8192))]);
      final first = _app1([..._tiffHeader(8), ...ifd]);
      // An APP1 of no content, then `Exif\0\0` and a header as bytes
      // before the next marker, which decoding reads as its EXIF.
      final short = [
        0xFF, 0xE1, 0x00, 0x02, ...'Exif'.codeUnits, 0, 0, //
        ..._tiffHeader(0),
      ];
      final after = List.filled(_ffEnough, 0xFF);
      expect(convert(jpeg([first, short], after: after), {}), entries);
    });

    test('the entries of every stream of a file count together', () {
      // Two tiles, each reading some 60 000 entries: within the limit each,
      // past it together.
      final ifd = _ifd([(0x8769, 4, 1, _le32(8192))]);
      final tile = jpeg([
        _app1([..._tiffHeader(8), ...ifd]),
      ], after: List.filled(_ffEnough, 0xFF));
      expect(
        convert(_jpegTiff(64, 64, [tile], tileWidth: 64, tileHeight: 64), {}),
        converted,
      );
      expect(
        convert(_jpegTiff(128, 64, [tile], tileWidth: 64, tileHeight: 64), {}),
        entries,
      );
    });

    test('a JPEG decoded again reads its EXIF again', () {
      // A baseline frame whose first scan names its component, then a
      // second scan: decoded twice, its 60 000 entries count twice.
      final ifd = _ifd([(0x8769, 4, 1, _le32(8192))]);
      final app1 = _app1([..._tiffHeader(8), ...ifd]);
      Uint8List baseline(int scans) => Uint8List.fromList([
        ..._scansOnly(64, 48, scans, frameMarker: 0xC0, afterStart: app1),
        ...List.filled(_ffEnough, 0xFF),
      ]);
      expect(jpegScanBound(baseline(2), 64, 48, 40000000).decodes, 2);
      expect(convert(baseline(1), {}), isNot(entries));
      expect(convert(baseline(2), {}), entries);
      // A tile too.
      expect(convert(_jpegTiff(64, 48, [baseline(1)]), {}), isNot(entries));
      expect(convert(_jpegTiff(64, 48, [baseline(2)]), {}), entries);
    });

    test('the review\'s shape: an APP1 of 64 directories that point past '
        'it, then APP1s of a header alone, is refused at once', () {
      final directories = [
        for (var i = 0; i < 64; i++)
          _ifd([
            for (final tag in const [0x8769, 0xa005, 0x8825])
              (tag, 4, 1, _le32(8192)),
          ], next: i == 63 ? 0 : 8 + (i + 1) * (2 + 3 * 12 + 4)),
      ];
      final first = _app1([
        ..._tiffHeader(8),
        for (final directory in directories) ...directory,
      ]);
      final header = _app1(_tiffHeader(0));
      final after = List.filled(1 << 20, 0xFF);
      for (final bytes in [
        jpeg([first], after: after),
        jpeg([first, for (var i = 0; i < 16; i++) header], after: after),
        tiled([first, for (var i = 0; i < 16; i++) header], after: after),
      ]) {
        expect(
          timed(() => expect(convert(bytes, {}), entries)),
          lessThan(const Duration(seconds: 1)),
        );
      }
    });

    test('the review\'s shapes of round 9: signed-byte pointers, and '
        'pointers off the bytes, tried again by APP1s of a header alone, are '
        'refused at once', () {
      // 64 directories of the three sub-directory tags, each a pointer of
      // [type] with the 4 bytes [value].
      List<int> directories(int type, int value) => _app1([
        ..._tiffHeader(8),
        for (var i = 0; i < 64; i++)
          ..._ifd([
            for (final tag in const [0x8769, 0xa005, 0x8825])
              (tag, type, 1, _le32(value)),
          ], next: i == 63 ? 0 : 8 + (i + 1) * (2 + 3 * 12 + 4)),
      ]);
      final header = _app1(_tiffHeader(0));
      for (final (first, headers, after) in [
        // A signed byte is the buffer's first byte: FF, -1, for a file; the
        // TIFF's I, 73, for a tile. The value, 16, is not read. 300 KB of
        // zeros after the end of image for the directories to be read in.
        (directories(6, 16), 256, List.filled(300 << 10, 0)),
        // A LONG off the bytes: each attempt throws, and is tried again.
        (directories(4, 0x7FFFFFFF), (1 << 20) ~/ 18, const <int>[]),
      ]) {
        final app1s = [first, for (var i = 0; i < headers; i++) header];
        for (final bytes in [
          jpeg(app1s, after: after),
          tiled(app1s, after: after),
        ]) {
          expect(
            timed(() => expect(convert(bytes, {}), entries)),
            lessThan(const Duration(seconds: 1)),
          );
        }
      }
    });

    test('each entry is read where the reader is left: 8 bytes on after an '
        'unknown type, at its value after one that does not fit', () {
      // A first entry of an unknown type, then 1 398 RATIONAL entries that
      // all read the same 12 KB, 4 bytes off where entries of 12 bytes
      // each would be.
      Uint8List shifted(int copies) =>
          jpeg([for (var i = 0; i < copies; i++) _app1(_shiftedExif())]);
      expect(convert(shifted(1), {}), share);
      final big = shifted(36);
      expect(big.length, greaterThan(1000000));
      expect(
        timed(() => expect(convert(big, {}), share)),
        lessThan(const Duration(seconds: 1)),
      );
      expect(
        timed(
          () => expect(
            convert(
              tiled([for (var i = 0; i < 36; i++) _app1(_shiftedExif())]),
              {},
            ),
            share,
          ),
        ),
        lessThan(const Duration(seconds: 1)),
      );
      // A value that does not fit leaves the reader at it: the next entry
      // is read there, a RATIONAL of 12 KB read 1 398 times again.
      expect(convert(jpeg([_app1(_shiftedExif(unfit: true))]), {}), share);
    });
  });

  group('TIFF and WebP EXIF, read as package:image reads it', () {
    final share = isA<ImageTooLargeException>().having(
      (e) => e.message,
      'message',
      contains('share'),
    );
    final entries = isA<ImageTooLargeException>().having(
      (e) => e.message,
      'message',
      contains('directory entries'),
    );
    Duration timed(void Function() body) {
      final watch = Stopwatch()..start();
      body();
      return watch.elapsed;
    }

    test('a TIFF and a WebP whose EXIF an encoder wrote, with EXIF and GPS '
        'directories, convert, and so does a phone\'s EXIF in a WebP', () {
      img.Image photo(int frames) {
        final photo = img.Image(width: 8, height: 8);
        for (var i = 1; i < frames; i++) {
          photo.addFrame(img.Image(width: 8, height: 8));
        }
        photo.exif.imageIfd['Make'] = img.IfdValueAscii('Camera');
        photo.exif.imageIfd['Model'] = img.IfdValueAscii('Model 7');
        photo.exif.imageIfd['XResolution'] = img.IfdValueRational(72, 1);
        photo.exif.exifIfd['ExposureTime'] = img.IfdValueRational(1, 120);
        photo.exif.exifIfd['FNumber'] = img.IfdValueRational(18, 10);
        photo.exif.exifIfd['ISOSpeedRatings'] = img.IfdValueShort(50);
        photo.exif.gpsIfd['GPSLatitudeRef'] = img.IfdValueAscii('S');
        photo.exif.gpsIfd['GPSLatitude'] = img.IfdValueRational.list([
          img.Rational(6, 1),
          img.Rational(12, 1),
          img.Rational(3000, 100),
        ]);
        return photo;
      }

      final tiff = img.encodeTiff(photo(1));
      expect(
        img.TiffDecoder().decode(tiff)!.exif.directories['ifd0']!.sub.keys,
        containsAll(['exif', 'gps']),
      );
      expect(convert(tiff, {}), converted);
      for (final frames in [1, 3]) {
        expect(convert(img.encodeWebP(photo(frames)), {}), converted);
      }
      expect(convert(webpWith(2, 'EXIF', _phoneExif()), {}), converted);
    });

    test("the review's shapes of round 10: an EXIF pointer that reads the "
        'header as a directory, in a TIFF and a WebP, and signed-byte '
        'pointers in a TIFF of 64 pages, are refused at once', () {
      // A LONG of 0, and the types IfdValue.toInt gives 0 for.
      for (final (type, value) in [
        (4, _le32(0)),
        (2, const [0, 0, 0, 0]),
        (7, const [0x40, 0, 0, 0]),
        (11, _le32(0x3F800000)),
        (12, _le32(0)),
      ]) {
        final tiff = Uint8List.fromList(_headerExif(type, value));
        expect(
          timed(() => expect(convert(tiff, {}), share, reason: '$type')),
          lessThan(const Duration(seconds: 1)),
        );
      }
      for (final frames in [1, 8]) {
        final webp = webpWith(
          frames,
          'EXIF',
          _headerExif(2, const [0, 0, 0, 0], page: false),
        );
        expect(
          timed(() => expect(convert(webp, {}), share)),
          lessThan(const Duration(seconds: 1)),
        );
      }
      // A signed byte in a WebP is its value, 0x60, read from a list of the
      // chunk's code units, not the file's first byte (R, 82, where a
      // directory of no entry is): 65 535 entries of a type past 13 at 96.
      final signed = webpWith(2, 'EXIF', [
        ..._tiffHeader(8),
        ..._ifd([
          (0x8769, 6, 1, const [0x60, 0, 0, 0]),
        ]),
        ...List.filled(96 - 26, 0),
        ...List.filled(2 + 0xFFFF * 8, 0xFF),
      ]);
      expect(
        timed(() => expect(convert(signed, {}), entries)),
        lessThan(const Duration(seconds: 1)),
      );
      expect(
        timed(() => expect(convert(_signedBytePages(), {}), entries)),
        lessThan(const Duration(seconds: 1)),
      );
    });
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
          final scans = jpegScanBound(bytes, 8, 8, 40000000).scans;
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
      // A 64 x 48 tile at a limit of its pixels allows 13 scans: 16 times
      // its blocks, its frame counting as three scans more. The decoder of
      // a tile allows 100.
      for (final compression in [7, 6]) {
        expect(
          convert(
            _jpegTiff(64, 48, [
              _progressiveJpeg(64, 48, 13),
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
              _progressiveJpeg(64, 48, 14),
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
      // Two tiles: 13 and 13 scans are the budget of the page, 13 and 14
      // past it, though each tile alone is within it.
      expect(
        convert(
          _jpegTiff(128, 48, [
            _progressiveJpeg(64, 48, 13),
            _progressiveJpeg(64, 48, 13),
          ]),
          {},
          maxPixels: 128 * 48,
        ),
        converted,
      );
      expect(
        convert(
          _jpegTiff(128, 48, [
            _progressiveJpeg(64, 48, 13),
            _progressiveJpeg(64, 48, 14),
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

    test("a tile's scans count the blocks of its own frame, not its size", () {
      // A 256 x 256 tile at a limit of its pixels allows 13 scans of its
      // size. A frame of 1 x 65 535 fits its pixels, but every scan of it
      // goes over 8 192 blocks where the tile has 1 024.
      expect(
        convert(
          _jpegTiff(
            256,
            256,
            [_progressiveJpeg(256, 256, 13)],
            tileWidth: 256,
            tileHeight: 256,
          ),
          {},
          maxPixels: 256 * 256,
        ),
        converted,
      );
      expect(
        convert(
          _jpegTiff(
            256,
            256,
            [_progressiveJpeg(1, 65535, 16)],
            tileWidth: 256,
            tileHeight: 256,
          ),
          {},
          maxPixels: 256 * 256,
        ),
        isA<ImageTooLargeException>().having(
          (e) => e.message,
          'message',
          contains('scans'),
        ),
      );
    });

    test("a tile's frame counts once more, as three scans: decoding lays "
        'out, transforms and writes all of its blocks', () {
      // 1 x 65 535 in a 256 x 256 tile: its frame alone is 8 x 3 times the
      // tile's blocks, past the 16 of the budget with a single scan.
      // 1 x 8 192 (its frame the tile's 1 024 blocks) takes 13 scans.
      Object? tile(Uint8List stream) => convert(
        _jpegTiff(256, 256, [stream], tileWidth: 256, tileHeight: 256),
        {},
        maxPixels: 256 * 256,
      );
      final scansRefused = isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        contains('scans'),
      );
      expect(tile(_progressiveJpeg(1, 65535, 1)), scansRefused);
      expect(tile(_progressiveJpeg(1, 8192, 13)), converted);
      expect(tile(_progressiveJpeg(1, 8192, 14)), scansRefused);
    });

    test('a frame header in a tile larger than the tile does not raise its '
        'budget', () {
      // 100 tiles of 64 x 48 in 13 scans each are the budget of the page.
      // A frame header of 65 535 x 1 in a comment past the first scan of
      // one of them (counted from there on, as every `FF Cn`) is no frame
      // its decoder takes (past the tile's pixels), though it is within the
      // page's.
      final stream = _progressiveJpeg(64, 48, 13);
      final header = _frameHeader(65535, 1);
      final fenced = Uint8List.fromList([
        ...stream.sublist(0, stream.length - 2),
        0xFF, 0xFE, ..._be16(2 + header.length), ...header, //
        0xFF, 0xD9,
      ]);
      expect(
        convert(
          _jpegTiff(640, 480, [fenced, for (var i = 1; i < 100; i++) stream]),
          {},
          maxPixels: 640 * 480,
        ),
        converted,
      );
    });

    test('a frame header in a comment after the first scan is passed over '
        'as decoding passes it; after an unknown marker the walk steps back '
        'where the decoder does, or ends where it throws', () {
      // 64 x 48 in a frame of its own allows 21 scans at a limit of 4 096
      // pixels (65 536 scanned). A header of 64 x 64 in a comment past the
      // first scan is passed over with the comment.
      final header = _frameHeader(64, 64);
      final comment = [0xFF, 0xFE, ..._be16(2 + header.length), ...header];
      final scansRefused = isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        contains('scans'),
      );
      Object? scans(int count, {List<int> beforeScans = const []}) => convert(
        _scansOnly(
          64,
          48,
          count,
          afterFirstScan: comment,
          beforeScans: beforeScans,
        ),
        {},
        maxPixels: 64 * 64,
      );
      expect(scans(21), isNot(scansRefused));
      expect(scans(22), scansRefused);
      // A DNL whose block ends in `FF FE 00`: the decoder steps back and
      // goes on, and so does the walk.
      expect(scans(22, beforeScans: _stepBack), scansRefused);
      expect(
        jpegScanBound(
          _scansOnly(64, 48, 22, beforeScans: _stepBack),
          64,
          48,
          4096,
        ).scans,
        22,
      );
      // One that does not: the decoder throws there, and the walk ends.
      expect(
        jpegScanBound(
          _scansOnly(64, 48, 22, beforeScans: _dnl),
          64,
          48,
          4096,
        ).scans,
        0,
      );
      // A frame type the decoder does not decode (SOF3) throws even when
      // its block ends as a step back would.
      final sof3 = _scansOnly(
        64,
        48,
        22,
        afterStart: const [
          0xFF,
          0xC3,
          0x00,
          0x06,
          0x00,
          0xFF,
          0xFE,
          0x00,
          0x02,
        ],
      );
      expect(jpegScanBound(sof3, 64, 48, 4096).scans, 0);
      expect(
        scans(22, beforeScans: _dnl),
        isA<ImageConversionException>()
            .having((e) => e, 'type', isNot(isA<ImageTooLargeException>()))
            .having((e) => e.message, 'message', contains('Unknown JPEG')),
      );
    });

    test('a restart interval makes every scan go over whole intervals of '
        'MCUs, whatever the size of the frame', () {
      // 8 x 8 with three components sampled 4 x 4: one MCU of 48 blocks.
      // The decoder goes over 65 535 MCUs a scan with a restart interval of
      // 65 535 (blocks past the frame are passed over without error).
      const sampled = [(1, 0x44), (2, 0x44), (3, 0x44)];
      Uint8List tiny(int scans, int? interval) => _scansOnly(
        8,
        8,
        scans,
        components: sampled,
        selectors: const [1, 2, 3],
        restartInterval: interval,
      );
      expect(convert(tiny(100, null), {}), isNot(refused));
      expect(convert(tiny(100, 65535), {}), refused);
      expect(convert(tiny(100, 65535), {}, maxPixels: 1000000), refused);
      // Behind a step back, as the decoder reads it.
      final behind = _scansOnly(
        8,
        8,
        4,
        components: sampled,
        selectors: const [1, 2, 3],
        restartInterval: 65535,
        beforeScans: _stepBack,
      );
      expect(jpegScanBound(behind, 8, 8, 40000000).cost, 4 * 65535 * 3072);
      expect(convert(behind, {}), refused);
      // At the default limit: 65 535 x 48 blocks a scan allow 3.
      expect(jpegScanBound(tiny(1, 65535), 8, 8, 40000000).cost, 65535 * 3072);
      expect(convert(tiny(3, 65535), {}), isNot(refused));
      expect(convert(tiny(4, 65535), {}), refused);
      // A scan of one component goes over its blocks in intervals.
      expect(
        jpegScanBound(
          _scansOnly(64, 48, 1, restartInterval: 100),
          64,
          48,
          40000000,
        ).cost,
        100 * 64,
      );
      // Real files overhang by less than an interval: a 4:2:0 photo with an
      // interval of one row of MCUs (250) counts the same as without one,
      // and with an interval of 251 within a hundredth.
      const photo = [(1, 0x22), (2, 0x11), (3, 0x11)];
      for (final selectors in [
        const [1, 2, 3],
        const [1],
        const [2],
      ]) {
        double cost(int? interval) => jpegScanBound(
          _scansOnly(
            4000,
            3000,
            10,
            components: photo,
            selectors: selectors,
            restartInterval: interval,
          ),
          4000,
          3000,
          40000000,
        ).cost;
        expect(cost(250), cost(null), reason: '$selectors');
        expect(cost(251) / cost(null), lessThan(1.01), reason: '$selectors');
      }
    });

    test('a restart interval in the tiles of a TIFF counts the same', () {
      final scansRefused = isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        contains('scans'),
      );
      // 100 tiles of 64 x 64 in 13 scans each are the budget of a 640 x 640
      // page; with an interval of 65 535 each scan goes over 65 535 blocks.
      Uint8List tiff(int? interval, {List<int> selectors = const [1]}) =>
          _jpegTiff(
            640,
            640,
            [
              _scansOnly(
                64,
                64,
                13,
                selectors: selectors,
                restartInterval: interval,
              ),
            ],
            tileWidth: 64,
            tileHeight: 64,
          );
      expect(
        convert(tiff(null), {}, maxPixels: 640 * 640),
        isNot(scansRefused),
      );
      expect(convert(tiff(65535), {}, maxPixels: 640 * 640), scansRefused);
      expect(convert(tiff(65535), {}), scansRefused);
      expect(convert(tiff(65535, selectors: const [1, 1]), {}), scansRefused);
    });

    test('a component named more than once in a scan counts each time', () {
      // 64 x 48 grey at a limit of its pixels allows 16 scans of it; a scan
      // naming it four times goes over it four times: 4.
      Object? scans(int count, {List<int> beforeScans = const []}) => convert(
        _scansOnly(
          64,
          48,
          count,
          selectors: const [1, 1, 1, 1],
          beforeScans: beforeScans,
        ),
        {},
        maxPixels: 64 * 48,
      );
      expect(scans(4), isNot(refused));
      expect(scans(5), refused);
      // Behind a step back, the same.
      expect(scans(4, beforeScans: _stepBack), isNot(refused));
      expect(scans(5, beforeScans: _stepBack), refused);
    });

    test('a frame header that lists a component more than once is read as the '
        "decoder's map keeps it: the last entry of an id counts", () {
      Object? scans(
        int count,
        int side,
        List<(int, int)> components,
        List<int> ids, {
        int? interval,
      }) => convert(
        _scansOnly(
          side,
          side,
          count,
          components: components,
          selectors: ids,
          restartInterval: interval,
        ),
        {},
        maxPixels: side * side,
      );
      // Id 1 sampled 1 x 1, then 4 x 4: the decoder keeps the last, so its
      // blocks are those of 4 x 4 in MCUs of 32 x 32. 40 x 40 pads to
      // 64 x 64, 4 096 pixels a scan where the frame has 1 600: 6 scans.
      const resampled = [(1, 0x11), (1, 0x44)];
      expect(scans(6, 40, resampled, const [1]), isNot(refused));
      expect(scans(7, 40, resampled, const [1]), refused);
      // Ids 1, 2, 3, 1, 2, 3: six entries, three components; a scan of
      // all three goes over three times the frame, 5 scans.
      const twice = [
        (1, 0x11), (2, 0x11), (3, 0x11), (1, 0x11), (2, 0x11), (3, 0x11), //
      ];
      expect(scans(5, 96, twice, const [1, 2, 3]), isNot(refused));
      expect(scans(6, 96, twice, const [1, 2, 3]), refused);
      expect(scans(1, 96, twice, const [1, 2, 3], interval: 65535), refused);
      // Five ids: the decoder refuses the frame, and the walk ends there.
      const five = [(1, 0x11), (2, 0x11), (3, 0x11), (4, 0x11), (5, 0x11)];
      expect(
        jpegScanBound(
          _scansOnly(96, 96, 20, components: five, selectors: const [1]),
          96,
          96,
          9216,
        ).scans,
        0,
      );
    });

    test('the restart interval in force is the last before the scan', () {
      // 100 scans of an MCU of 48 blocks: an interval of 65 535 is past
      // the budget, but a second `FF DD` of 0 before the scans ends it.
      Uint8List tiny(List<int> beforeScans) => _scansOnly(
        8,
        8,
        100,
        components: const [(1, 0x44), (2, 0x44), (3, 0x44)],
        selectors: const [1, 2, 3],
        restartInterval: 65535,
        beforeScans: beforeScans,
      );
      expect(convert(tiny(const []), {}), refused);
      expect(
        convert(tiny(const [0xFF, 0xDD, 0x00, 0x04, 0x00, 0x00]), {}),
        isNot(refused),
      );
    });

    test('an interval defined in a comment does not count; the one in force '
        'does', () {
      // 2 040 x 2 056 grey is 65 535 blocks. The decoder rounds them up to
      // an interval of 65 534 in force: twice the frame a scan naming it
      // twice, 8 such scans twice the budget. An interval of 65 535 in a
      // comment would round them to once.
      Uint8List scans({List<int> beforeScans = const []}) => _scansOnly(
        2040,
        2056,
        8,
        selectors: const [1, 1],
        restartInterval: 65534,
        segment: (0xFE, const [0xFF, 0xDD, 0x00, 0x04, 0xFF, 0xFF]),
        beforeScans: beforeScans,
      );
      for (final bytes in [scans(), scans(beforeScans: _stepBack)]) {
        final counted = jpegScanBound(bytes, 2040, 2056, 2040 * 2056);
        expect(counted.cost, greaterThan(1.9 * 16 * 2040 * 2056));
        expect(convert(bytes, {}, maxPixels: 2040 * 2056), refused);
      }
    });

    test(
      'an AC refinement scan past the 63rd coefficient counts its steps',
      () {
        // A spectral end of 79 (the decoder's zigzag table has 80 entries)
        // goes 79 steps a block where one of 63 goes 63: 12 such scans fit
        // the budget of 64 x 48, 13 do not; of 63, 16 do.
        Object? scans(int count, int end) => convert(
          _scansOnly(64, 48, count, spectral: (1, end, 0x10)),
          {},
          maxPixels: 64 * 48,
        );
        expect(scans(16, 63), isNot(refused));
        expect(scans(12, 79), isNot(refused));
        expect(scans(13, 79), refused);
        // Past 79 the decoder fails at the first block; counted as 79.
        expect(scans(12, 200), isNot(refused));
        expect(scans(13, 200), refused);
        // A baseline scan goes over all 64 coefficients whatever its end.
        expect(
          jpegScanBound(
            _scansOnly(64, 48, 1, frameMarker: 0xC0, spectral: (1, 79, 0)),
            64,
            48,
            40000000,
          ).cost,
          3072,
        );
      },
    );

    test('a Huffman table whose values run past its segment is refused '
        'before decoding', () {
      // `package:image` reads a table's values to the end of the file,
      // not of its segment: a segment of 21 bytes declares 2 040 codes (of
      // 9 to 16 bits) whose values are the bytes after it, and each makes a
      // full tree; 100 000 of them took about 6 s to decode.
      final flood = [
        for (var i = 0; i < 1000; i++) ...[
          0xFF, 0xC4, 0x00, 0x13, 0x00, //
          ...List.filled(8, 0), ...List.filled(8, 255),
        ],
      ];
      final damaged = isA<ImageConversionException>().having(
        (e) => e.message,
        'message',
        contains('Huffman table'),
      );
      expect(convert(_scansOnly(8, 8, 1, afterStart: flood), {}), damaged);
      // One table cut short: its 17 bytes run past the segment.
      expect(
        convert(
          _scansOnly(
            8,
            8,
            1,
            afterStart: const [0xFF, 0xC4, 0x00, 0x05, 0, 1, 0],
          ),
          {},
        ),
        damaged,
      );
      // Behind a step back, as the decoder reads it.
      expect(
        convert(
          _scansOnly(
            8,
            8,
            1,
            beforeScans: [..._stepBackTo(0xC4), ...flood.sublist(3, 21)],
          ),
          {},
        ),
        damaged,
      );
      // At the end of the bytes, a segment longer than they are: its block
      // ends with them, and a table cut there runs past it.
      final ended = _scansOnly(8, 8, 1);
      expect(
        convert(
          Uint8List.fromList([
            ...ended.sublist(0, ended.length - 2),
            0xFF, 0xC4, 0x00, 0x40, 0x00, 1, //
          ]),
          {},
        ),
        damaged,
      );
      // In the tiles of a TIFF.
      expect(
        convert(
          _jpegTiff(64, 48, [
            _scansOnly(64, 48, 1, afterStart: flood.sublist(0, 21)),
          ]),
          {},
        ),
        damaged,
      );
      // Tables whose values are inside their segment (four in one, as
      // encoders write them, and a thousand more) convert.
      const table = [
        0x00,
        1,
        ...[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        0x00,
      ];
      final tables = [
        0xFF, 0xC4, ..._be16(2 + 4 * table.length), //
        for (var i = 0; i < 4; i++) ...table,
        for (var i = 0; i < 1000; i++) ...[
          0xFF,
          0xC4,
          ..._be16(2 + table.length),
          ...table,
        ],
      ];
      final jpeg = _progressiveJpeg(64, 48, 10);
      expect(
        convert(
          Uint8List.fromList([
            ...jpeg.sublist(0, 2),
            ...tables,
            ...jpeg.sublist(2),
          ]),
          {
            'width': [32],
          },
        ),
        converted,
      );
    });

    group('the walk is linear in the file (timings indicative, bounds '
        'generous)', () {
      // 64 directories of 4 tags pointing at the same 1 KB: EXIF whose
      // directories share their values, which the decoder parses.
      final shared = sharedTiff(64, 1024, tags: const [270, 271, 272, 305]);
      final shareRefused = isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        contains('share'),
      );
      // A Huffman table of 21 bytes (class and id, 16 counts, 4 values)
      // whose values spell a table segment marker and a length of 65 522:
      // each such candidate covers the next 3 120 tables, all of which fit.
      const unit = [
        0x00, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
        0xFF, 0xC4, 0xFF, 0xF2,
      ];
      final chain = [
        for (var i = 0; i < (1 << 20) ~/ unit.length; i++) ...unit,
      ];
      Duration timed(void Function() body) {
        final watch = Stopwatch()..start();
        body();
        return watch.elapsed;
      }

      test('1 MiB of Huffman tables behind an unknown marker', () {
        // Where the decoder throws (a DNL with no step back), the walk ends.
        final plain = _scansOnly(8, 8, 1, beforeScans: [..._dnl, ...chain]);
        expect(
          timed(() => convert(plain, {})),
          lessThan(const Duration(seconds: 1)),
        );
        late JpegScans counted;
        expect(
          timed(() => counted = jpegScanBound(plain, 8, 8, 64)),
          lessThan(const Duration(seconds: 1)),
        );
        expect(counted.scans, 0);
        // Behind a step back to a table segment of 65 522 bytes: the
        // decoder reads its 3 120 tables, then finds the next segment in
        // the values after them, and the walk with it, each table once.
        final behind = _scansOnly(
          8,
          8,
          1,
          beforeScans: [..._stepBackTo(0xC4, 0xFF), 0xF2, ...chain],
        );
        expect(
          timed(() => jpegScanBound(behind, 8, 8, 64)),
          lessThan(const Duration(seconds: 1)),
        );
      });

      test('EXIF in the JPEG tiles of a TIFF is checked as a JPEG file\'s', () {
        final body = _progressiveJpeg(64, 64, 2);
        Uint8List tile(int segments) {
          final app1 = [
            0xFF, 0xE1, ..._be16(2 + 6 + shared.length), //
            ...'Exif'.codeUnits, 0, 0, ...shared,
          ];
          return Uint8List.fromList([
            ...body.sublist(0, 2),
            for (var i = 0; i < segments; i++) ...app1,
            ...body.sublist(2),
          ]);
        }

        Uint8List tiff(int segments) =>
            _jpegTiff(64, 64, [tile(segments)], tileWidth: 64, tileHeight: 64);
        expect(convert(tiff(0), {}), converted);
        expect(convert(tiff(1), {}), shareRefused);
        final big = tiff((1 << 20) ~/ (10 + shared.length));
        expect(big.length, greaterThan(1000000));
        expect(
          timed(() => expect(convert(big, {}), shareRefused)),
          lessThan(const Duration(seconds: 1)),
        );
      });

      test('EXIF behind a step back is checked', () {
        final one = _scansOnly(
          8,
          8,
          1,
          beforeScans: _exifBehindStepBack(shared),
        );
        expect(convert(one, {}), shareRefused);
        final unit = _exifBehindStepBack(shared);
        final many = _scansOnly(
          8,
          8,
          1,
          beforeScans: [
            for (var i = 0; i < (1 << 20) ~/ unit.length; i++) ...unit,
          ],
        );
        expect(
          timed(() => expect(convert(many, {}), shareRefused)),
          lessThan(const Duration(seconds: 1)),
        );
        // EXIF that shares nothing, behind a step back, converts.
        final plainExif = [...shared.sublist(0, 8), 0, 0, 0, 0, 0, 0];
        expect(
          convert(
            Uint8List.fromList([
              ..._progressiveJpeg(64, 48, 2).sublist(0, 2),
              ..._exifBehindStepBack(plainExif),
              ..._progressiveJpeg(64, 48, 2).sublist(2),
            ]),
            {},
          ),
          converted,
        );
      });
    });

    test('a baseline JPEG decoded again counts its first scan and its frame '
        'once more', () {
      // A baseline scan of every component is decoded a band at a time; a
      // second scan makes the decoder start over (as does EXIF or Adobe
      // data after the first scan): 12 scans, the first again and the frame
      // as three are the budget.
      Uint8List baseline(int scans, {List<int> afterFirstScan = const []}) =>
          _scansOnly(
            64,
            48,
            scans,
            frameMarker: 0xC0,
            afterFirstScan: afterFirstScan,
          );
      expect(jpegScanBound(baseline(1), 64, 48, 40000000).decodes, 1);
      expect(jpegScanBound(baseline(2), 64, 48, 40000000).decodes, 2);
      expect(jpegScanBound(baseline(2), 64, 48, 40000000).cost, 3 * 3072);
      const app1 = [0xFF, 0xE1, 0x00, 0x02];
      expect(
        jpegScanBound(
          baseline(1, afterFirstScan: app1),
          64,
          48,
          40000000,
        ).decodes,
        2,
      );
      const app14 = [0xFF, 0xEE, 0x00, 0x02];
      expect(
        jpegScanBound(
          baseline(1, afterFirstScan: app14),
          64,
          48,
          40000000,
        ).decodes,
        2,
      );
      // A first scan of a single component sampled 2 x 2 is not decoded a
      // band at a time: once.
      expect(
        jpegScanBound(
          _scansOnly(
            64,
            48,
            2,
            frameMarker: 0xC0,
            components: const [(1, 0x22)],
          ),
          64,
          48,
          40000000,
        ).decodes,
        1,
      );
      // Progressive, or a first scan of one of three components, is decoded
      // once.
      expect(jpegScanBound(_scansOnly(64, 48, 2), 64, 48, 40000000).decodes, 1);
      expect(
        jpegScanBound(
          _scansOnly(
            64,
            48,
            2,
            frameMarker: 0xC0,
            components: const [(1, 0x11), (2, 0x11), (3, 0x11)],
          ),
          64,
          48,
          40000000,
        ).decodes,
        1,
      );
      expect(convert(baseline(12), {}, maxPixels: 64 * 48), isNot(refused));
      expect(convert(baseline(13), {}, maxPixels: 64 * 48), refused);
      // Behind a step back, the same.
      final behind = _scansOnly(
        64,
        48,
        2,
        frameMarker: 0xC0,
        beforeScans: _stepBack,
      );
      expect(jpegScanBound(behind, 64, 48, 40000000).decodes, 2);
      expect(jpegScanBound(behind, 64, 48, 40000000).cost, 3 * 3072);
      // A tile decoded again counts its frame twice: 9 scans, the first
      // again and the frame as six are the budget of a one-tile page.
      Object? tile(int scans) =>
          convert(_jpegTiff(64, 48, [baseline(scans)]), {}, maxPixels: 64 * 48);
      final scansRefused = isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        contains('scans'),
      );
      expect(tile(9), isNot(scansRefused));
      expect(tile(10), scansRefused);
    });

    test(
      'the size is the frame header\'s the walk reads: a JPEG with '
      'restart markers followed by other bytes (a motion photo) converts',
      () {
        // Baseline grey 16 x 8: two blocks, a restart interval of one, so a
        // restart marker between them. One bit each for DC (a difference of
        // 0) and AC (end of block), padded with ones.
        final restarted = Uint8List.fromList([
          0xFF, 0xD8, //
          0xFF, 0xDB, ..._be16(67), 0, ...List.filled(64, 1),
          0xFF, 0xC0, ..._be16(11), 8, ..._be16(8), ..._be16(16), 1, 1, 0x11, 0,
          0xFF, 0xC4, ..._be16(20), 0x00, 1, ...List.filled(15, 0), 0x00,
          0xFF, 0xC4, ..._be16(20), 0x10, 1, ...List.filled(15, 0), 0x00,
          0xFF, 0xDD, 0x00, 0x04, 0x00, 0x01,
          0xFF, 0xDA, ..._be16(8), 1, 1, 0x00, 0, 63, 0x00,
          0x3F, 0xFF, 0xD0, 0x3F,
          0xFF, 0xD9,
        ]);
        expect(convert(restarted, {}), converted);
        final random = Random(7);
        final motion = Uint8List.fromList([
          ...restarted,
          for (var i = 0; i < 2000000; i++) random.nextInt(256),
        ]);
        expect(img.JpegDecoder().decode(motion)!.width, 16);
        expect(convert(motion, {}), converted);
      },
    );

    test('the walk ends at the end of image: what follows it (the video of '
        'a motion photo, a second image) is not counted', () {
      final photo = img.encodeJpg(img.Image(width: 4000, height: 3000));
      final alone = jpegScanBound(photo, 4000, 3000, 40000000);
      for (var megabytes = 1; megabytes <= 4; megabytes++) {
        final random = Random(megabytes);
        final bytes = Uint8List.fromList([
          ...photo,
          for (var i = 0; i < megabytes << 20; i++) random.nextInt(256),
        ]);
        final counted = jpegScanBound(bytes, 4000, 3000, 40000000);
        expect(counted.scans, alone.scans, reason: '$megabytes MB');
        expect(counted.cost, alone.cost, reason: '$megabytes MB');
        expect(
          convert(bytes, {
            'width': [32],
          }),
          converted,
          reason: '$megabytes MB',
        );
      }
      // A second JPEG of 100 scans of 8 000 x 5 000 after the first.
      final second = Uint8List.fromList([
        ..._scansOnly(8000, 5000, 1),
        ..._scansOnly(8000, 5000, 100),
      ]);
      expect(jpegScanBound(second, 8000, 5000, 40000000).scans, 1);
      // Scan headers right after the end of image are not read either.
      final scanHeaders = Uint8List.fromList([
        ..._scansOnly(8000, 5000, 1),
        for (var i = 0; i < 100; i++) ...[
          0xFF, 0xDA, 0x00, 0x08, 1, 1, 0x00, 0, 0, 0x00, //
        ],
      ]);
      expect(jpegScanBound(scanHeaders, 8000, 5000, 40000000).scans, 1);
    });

    test('subsampled components count their blocks rounded to the MCU', () {
      // 64 x 48 with Y sampled 4 x 4: an MCU of 32 x 32, Y padded to
      // 64 x 64, Cb and Cr to 16 x 16 each: 4 608 pixels a scan of all
      // three, against 3 072 for the frame. The budget is 16 x 3 072.
      const subsampled = [(1, 0x44), (2, 0x11), (3, 0x11)];
      Object? scans(int count, List<int> selectors) => convert(
        _scansOnly(64, 48, count, components: subsampled, selectors: selectors),
        {},
        maxPixels: 64 * 48,
      );
      final scansRefused = isA<ImageTooLargeException>().having(
        (e) => e.message,
        'message',
        contains('scans'),
      );
      // Interleaved: 10 x 4 608 is within 49 152, 11 is past it.
      expect(scans(10, [1, 2, 3]), isNot(scansRefused));
      expect(scans(11, [1, 2, 3]), scansRefused);
      // Y alone: 64 x 64, 12 scans.
      expect(scans(12, [1]), isNot(scansRefused));
      expect(scans(13, [1]), scansRefused);
      // A chroma scan counts at least the frame: 16 scans.
      expect(scans(16, [2]), isNot(scansRefused));
      expect(scans(17, [2]), scansRefused);
      // A component the frame does not have: the decoder throws at the
      // first such scan, and the walk ends there.
      expect(
        scans(11, [9]),
        isA<ImageConversionException>()
            .having((e) => e, 'type', isNot(isA<ImageTooLargeException>()))
            .having((e) => e.message, 'message', contains('Invalid Component')),
      );
    });

    test('a JPEG tile outside the bytes given is refused, not read from '
        'the buffer behind them', () {
      final full = _jpegTiff(64, 48, [_progressiveJpeg(64, 48, 100)]);
      final directory = full.length - _progressiveJpeg(64, 48, 100).length;
      // The bytes given end before the tile; the buffer goes on.
      final view = Uint8List.sublistView(full, 0, directory);
      expect(
        convert(view, {}, maxPixels: 64 * 48),
        isA<ImageConversionException>()
            .having((e) => e, 'type', isNot(isA<ImageTooLargeException>()))
            .having((e) => e.message, 'message', contains('outside')),
      );
      // A tile that starts inside and ends past them too.
      final cut = Uint8List.sublistView(full, 0, full.length - 1);
      expect(
        convert(cut, {}, maxPixels: 64 * 48),
        isA<ImageConversionException>().having(
          (e) => e.message,
          'message',
          contains('outside'),
        ),
      );
    });

    test('a strip outside the bytes given is not read from the buffer '
        'behind them, whatever its compression', () async {
      // A deflate strip of white grey pixels, which package:image reads as
      // a view of the buffer behind the bytes it is given: what the bytes
      // given hold ends with the directory, the strip follows in the
      // buffer.
      final strip = zlib.encode(List.filled(64 * 48, 0xFF));
      final full = tiffPage({
        256: 64, // ImageWidth
        257: 48, // ImageLength
        258: 8, // BitsPerSample
        259: 8, // Compression: deflate
        262: 1, // PhotometricInterpretation: BlackIsZero
        277: 1, // SamplesPerPixel
        278: 48, // RowsPerStrip
      }, strip);
      final view = Uint8List.sublistView(full, 0, full.length - strip.length);
      final own = Uint8List.fromList(view);
      final manipulations = <String, List<Object?>>{
        'format': ['png'],
      };
      String outcome(Object? Function() convert) {
        try {
          final png = convert()! as Uint8List;
          return 'pixel ${img.decodePng(png)!.getPixel(10, 10).r}';
        } on ImageConversionException catch (error) {
          return '${error.runtimeType}';
        }
      }

      final expected = outcome(() => convertImageSync(own, manipulations));
      expect(expected, isNot('pixel 255'), reason: 'the strip is not there');
      expect(outcome(() => convertImageSync(view, manipulations)), expected);
      // On a worker, as the media library converts.
      Uint8List? onWorker;
      ImageConversionException? failure;
      try {
        onWorker = await convertImage(view, manipulations);
      } on ImageConversionException catch (error) {
        failure = error;
      }
      expect(outcome(() => onWorker ?? (throw failure!)), expected);
    });

    test('a JPEG tile whose frame is larger than the tile is a damaged '
        'file, not one too large', () {
      expect(
        convert(_jpegTiff(64, 48, [_progressiveJpeg(128, 96, 1)]), {}),
        isA<ImageConversionException>().having(
          (e) => e,
          'type',
          isNot(isA<ImageTooLargeException>()),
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
    ..add([0xFF, 0xC4, ..._be16(20), 0x00, 1, ...List.filled(15, 0), 0x00])
    ..add([0xFF, 0xC4, ..._be16(20), 0x10, 1, ...List.filled(15, 0), 0x00])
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
/// scan, [afterFirstScan] (bytes) right after it. The frame header is
/// [frameMarker] (progressive by default) with [components] (id and
/// sampling), each scan names [selectors], and a [restartInterval] is
/// defined (`FF DD`) after the frame header. Each scan's spectral
/// selection and successive approximation are [spectral].
Uint8List _scansOnly(
  int width,
  int height,
  int scans, {
  List<int> afterStart = const [],
  (int, List<int>)? segment,
  List<int> beforeScans = const [],
  List<int> afterFirstScan = const [],
  List<(int, int)> components = const [(1, 0x11)],
  List<int> selectors = const [1],
  int? restartInterval,
  int frameMarker = 0xC2,
  (int, int, int) spectral = (0, 0, 0x00),
}) => Uint8List.fromList([
  0xFF, 0xD8, //
  ...afterStart,
  0xFF, 0xDB, ..._be16(67), 0, ...List.filled(64, 1),
  0xFF, frameMarker, ..._be16(8 + 3 * components.length), 8, //
  ..._be16(height), ..._be16(width), components.length,
  for (final (id, sampling) in components) ...[id, sampling, 0],
  if (restartInterval != null) ...[
    0xFF, 0xDD, 0x00, 0x04, ..._be16(restartInterval), //
  ],
  if (segment case (final marker, final content)) ...[
    0xFF,
    marker,
    ..._be16(2 + content.length),
    ...content,
  ],
  ...beforeScans,
  for (var i = 0; i < scans; i++) ...[
    0xFF, 0xDA, ..._be16(6 + 2 * selectors.length), selectors.length, //
    for (final id in selectors) ...[id, 0x00],
    spectral.$1, spectral.$2, spectral.$3,
    if (i == 0) ...afterFirstScan,
  ],
  0xFF, 0xD9,
]);

/// A little-endian grey TIFF of [width] x [height] in tiles of
/// [tileWidth] x [tileHeight], each of [tiles] a JPEG stream
/// ([compression] 7, or 6 for old-style JPEG); a tile not given repeats
/// the first. [shared] tiles all point at
/// the bytes of the first, written once.
Uint8List _jpegTiff(
  int width,
  int height,
  List<Uint8List> tiles, {
  int compression = 7,
  bool shared = false,
  int tileWidth = 64,
  int tileHeight = 48,
}) {
  final count =
      ((width + tileWidth - 1) ~/ tileWidth) *
      ((height + tileHeight - 1) ~/ tileHeight);
  final streams = [for (var i = 0; i < count; i++) tiles[i % tiles.length]];
  final tags = <int, List<int>>{
    256: [width], // ImageWidth
    257: [height], // ImageLength
    258: [8], // BitsPerSample
    259: [compression], // Compression
    262: [1], // PhotometricInterpretation: BlackIsZero
    277: [1], // SamplesPerPixel
    322: [tileWidth], // TileWidth
    323: [tileHeight], // TileLength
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

/// A DNL segment (a marker the decoder does not know) whose block ends in
/// `FF FE 00`: the decoder steps back three bytes and reads an empty
/// comment (`FF FE 00 02`).
const _stepBack = [0xFF, 0xDC, 0x00, 0x06, 0x00, 0xFF, 0xFE, 0x00, 0x02];

/// A DNL segment with no step back: the decoder throws at it.
const _dnl = [0xFF, 0xDC, 0x00, 0x04, 0x00, 0x30];

/// A DNL segment whose block ends in `FF` [marker] [high]: the decoder
/// steps back three bytes and reads a segment of [marker] whose length's
/// high byte is [high]; the low byte and the content follow.
List<int> _stepBackTo(int marker, [int high = 0]) => [
  0xFF, 0xDC, 0x00, 0x06, 0x00, 0xFF, marker, high, //
];

/// An APP1 segment of EXIF [tiff] reached by a step back.
List<int> _exifBehindStepBack(List<int> tiff) {
  final length = 2 + 6 + tiff.length;
  return [
    ..._stepBackTo(0xE1, length >> 8),
    length & 0xFF,
    ...'Exif'.codeUnits,
    0,
    0,
    ...tiff,
  ];
}

/// [tiff] as the content of an APP1 segment of EXIF.
List<int> _app1(List<int> tiff) => [
  0xFF, 0xE1, ..._be16(2 + 6 + tiff.length), //
  ...'Exif'.codeUnits, 0, 0, ...tiff,
];

/// A little-endian TIFF header whose first directory is at [first].
List<int> _tiffHeader(int first) => [0x49, 0x49, 42, 0, ..._le32(first)];

List<int> _le16(int value) => [value & 0xFF, (value >> 8) & 0xFF];

List<int> _le32(int value) => [
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
];

/// A little-endian directory of [entries] (tag, type, count, the 4 bytes
/// of the value or its offset), and the offset of the next.
List<int> _ifd(List<(int, int, int, List<int>)> entries, {int next = 0}) => [
  ..._le16(entries.length),
  for (final (tag, type, count, value) in entries) ...[
    ..._le16(tag),
    ..._le16(type),
    ..._le32(count),
    ...value,
  ],
  ..._le32(next),
];

/// A directory whose first entry has a type past 13: the reader reads the
/// next 8 bytes on, not 12. From there, 1 398 RATIONAL entries of 12 KB
/// each, all of the same 12 KB after the directory. With [unfit], the
/// first entry is a RATIONAL too large for the block instead, whose offset
/// leaves the reader where the second entry starts.
List<int> _shiftedExif({bool unfit = false}) {
  const count = 1398;
  const values = 12 * 1024;
  // The directory at 8: its count, the first entry's 8 bytes (and, with
  // [unfit], its 4-byte offset), then the entries.
  final entriesAt = 8 + 2 + (unfit ? 12 : 8);
  final valuesAt = entriesAt + count * 12 + 4;
  return [
    ..._tiffHeader(8),
    ..._le16(count + 1),
    if (unfit) ...[
      ..._le16(0x9999), ..._le16(5), ..._le32(1 << 20), //
      ..._le32(entriesAt - 8),
    ] else ...[
      ..._le16(0x9999), ..._le16(0xFFFF), ..._le32(0), //
    ],
    for (var i = 0; i < count; i++) ...[
      ..._le16(0x1000 + i), ..._le16(5), ..._le32(values ~/ 8), //
      ..._le32(valuesAt - 8 + 8),
    ],
    ..._le32(0),
    ...List.filled(values + 8, 1),
  ];
}

/// EXIF as a phone writes it: an image directory (make, model, size,
/// resolution, software, date, and the offsets of its EXIF and GPS
/// directories, the EXIF one typed IFD), an EXIF directory of 30 entries
/// with a maker note of 4 KB and its interoperability directory, a GPS
/// directory, and a thumbnail directory with a JPEG of 6 KB.
List<int> _phoneExif() {
  List<int> ascii(String text) => [...text.codeUnits, 0];
  List<int> rational(int n, int d) => [..._le32(n), ..._le32(d)];
  // (tag, type, count, value bytes), or an offset to fill in.
  final out = BytesBuilder();
  final directories = <List<(int, int, int, Object)>>[
    [
      (0x010F, 2, 0, ascii('Phone Maker')),
      (0x0110, 2, 0, ascii('Phone 12 Pro')),
      (0x0112, 3, 1, _le16(1)),
      (0x011A, 5, 1, rational(72, 1)),
      (0x011B, 5, 1, rational(72, 1)),
      (0x0128, 3, 1, _le16(2)),
      (0x0131, 2, 0, ascii('17.1')),
      (0x0132, 2, 0, ascii('2026:12:20 10:00:00')),
      (0x8769, 13, 1, 'exif'),
      (0x8825, 4, 1, 'gps'),
    ],
    [
      (0x0103, 3, 1, _le16(6)),
      (0x011A, 5, 1, rational(72, 1)),
      (0x011B, 5, 1, rational(72, 1)),
      (0x0128, 3, 1, _le16(2)),
      (0x0201, 4, 1, 'thumbnail'),
      (0x0202, 4, 1, _le32(6144)),
    ],
    [
      (0x829A, 5, 1, rational(1, 120)),
      (0x829D, 5, 1, rational(18, 10)),
      (0x8822, 3, 1, _le16(2)),
      (0x8827, 3, 1, _le16(50)),
      (0x9000, 7, 4, '0232'.codeUnits),
      (0x9003, 2, 0, ascii('2026:12:20 10:00:00')),
      (0x9004, 2, 0, ascii('2026:12:20 10:00:00')),
      (0x9010, 2, 0, ascii('+07:00')),
      (0x9101, 7, 4, const [1, 2, 3, 0]),
      (0x9201, 10, 1, rational(6906891, 1000000)),
      (0x9202, 5, 1, rational(16959, 10000)),
      (0x9203, 10, 1, rational(-1234, 1000)),
      (0x9204, 10, 1, rational(0, 1)),
      (0x9207, 3, 1, _le16(5)),
      (0x9209, 3, 1, _le16(16)),
      (0x920A, 5, 1, rational(6, 1)),
      (
        0x9214,
        3,
        4,
        [..._le16(2015), ..._le16(1511), ..._le16(2217), ..._le16(1330)],
      ),
      (0x927C, 7, 4096, List.filled(4096, 7)),
      (0x9291, 2, 0, ascii('123')),
      (0x9292, 2, 0, ascii('123')),
      (0xA000, 7, 4, '0100'.codeUnits),
      (0xA001, 3, 1, _le16(65535)),
      (0xA002, 4, 1, _le32(4032)),
      (0xA003, 4, 1, _le32(3024)),
      (0xA005, 4, 1, 'interop'),
      (0xA217, 3, 1, _le16(2)),
      (0xA402, 3, 1, _le16(0)),
      (0xA403, 3, 1, _le16(0)),
      (0xA405, 3, 1, _le16(26)),
      (0xA406, 3, 1, _le16(0)),
    ],
    [(0x0001, 2, 0, ascii('R98')), (0x0002, 7, 4, '0100'.codeUnits)],
    [
      (0x0000, 1, 4, const [2, 2, 0, 0]),
      (0x0001, 2, 0, ascii('S')),
      (
        0x0002,
        5,
        3,
        [...rational(6, 1), ...rational(12, 1), ...rational(3456, 100)],
      ),
      (0x0003, 2, 0, ascii('E')),
      (
        0x0004,
        5,
        3,
        [...rational(106, 1), ...rational(49, 1), ...rational(1234, 100)],
      ),
      (0x0005, 1, 1, const [0]),
      (0x0006, 5, 1, rational(12345, 1000)),
      (0x0007, 5, 3, [...rational(3, 1), ...rational(0, 1), ...rational(0, 1)]),
      (0x001D, 2, 0, ascii('2026:12:20')),
    ],
  ];
  const names = ['ifd0', 'ifd1', 'exif', 'interop', 'gps'];
  // Each directory, then its values of more than 4 bytes, in order.
  List<int> bytesOf(Object value) => value as List<int>;
  int sizeOf(List<(int, int, int, Object)> directory) {
    var size = 2 + 12 * directory.length + 4;
    for (final (_, _, _, value) in directory) {
      if (value is List<int> && value.length > 4) {
        size += value.length + (value.length & 1);
      }
    }
    return size;
  }

  final offsets = <String, int>{};
  var at = 8;
  for (var i = 0; i < directories.length; i++) {
    offsets[names[i]] = at;
    at += sizeOf(directories[i]);
  }
  offsets['thumbnail'] = at;
  out.add(_tiffHeader(8));
  for (var i = 0; i < directories.length; i++) {
    final directory = directories[i];
    var values = offsets[names[i]]! + 2 + 12 * directory.length + 4;
    final tail = <int>[];
    out.add(_le16(directory.length));
    for (final (tag, type, count, value) in directory) {
      final data = value is String ? _le32(offsets[value]!) : bytesOf(value);
      out
        ..add(_le16(tag))
        ..add(_le16(type))
        ..add(_le32(type == 2 ? data.length : (value is String ? 1 : count)));
      if (data.length > 4) {
        out.add(_le32(values));
        tail.addAll(data);
        if (data.length.isOdd) {
          tail.add(0);
        }
        values += data.length + (data.length & 1);
      } else {
        out.add([...data, ...List.filled(4 - data.length, 0)]);
      }
    }
    out
      ..add(_le32(i == 0 ? offsets['ifd1']! : 0))
      ..add(tail);
  }
  out.add([0xFF, 0xD8, ...List.filled(6140, 0x55), 0xFF, 0xD9]);
  return out.takeBytes();
}

/// `FF` bytes after the end of image for an EXIF directory 8 KB on to read
/// some 60 000 entries of 8 bytes in: within the limit once, past it
/// twice.
const _ffEnough = 8192 + 60000 * 8;

/// An EXIF block, or with [page] a TIFF file of one 1 x 1 grey page, whose
/// first directory comes after 64 KB of values and points its EXIF
/// directory with a value of [type] and the 4 bytes [value] that
/// `IfdValue.toInt` gives 0 for: the reader reads the TIFF header as a
/// directory of 0x4949 entries, whose first, of a type past 13 (the low
/// half of the first directory's offset), takes it 8 bytes on, to 256
/// RATIONAL entries of 8 192 values each, all of the same 64 KB: 16 MiB of
/// values in 220 KB, whose zeros after the directory let the reader read
/// the rest of its entries and keep it.
List<int> _headerExif(int type, List<int> value, {bool page = true}) {
  const values = 65536;
  const at = 10 + 256 * 12;
  const first = at + values;
  final pixel = first + 2 + 12 * (page ? 10 : 1) + 4;
  return [
    ..._tiffHeader(first),
    0,
    0,
    for (var i = 0; i < 256; i++) ...[
      ..._le16(0x1000 + i),
      ..._le16(5),
      ..._le32(values ~/ 8),
      ..._le32(at),
    ],
    for (var i = 0; i < values ~/ 8; i++) ...[..._le32(1), ..._le32(1)],
    ..._ifd([
      if (page) ...[
        (256, 4, 1, _le32(1)),
        (257, 4, 1, _le32(1)),
        (258, 3, 1, _le32(8)),
        (259, 3, 1, _le32(1)),
        (262, 3, 1, _le32(1)),
        (273, 4, 1, _le32(pixel)),
        (277, 3, 1, _le32(1)),
        (278, 4, 1, _le32(1)),
        (279, 4, 1, _le32(1)),
      ],
      (0x8769, type, 1, value),
    ]),
    if (page) 0,
    ...List.filled(2 + 8 + 0x4948 * 12 - pixel, 0),
  ];
}

/// A TIFF of 64 pages of 1 x 1, each pointing its EXIF, interoperability
/// and GPS directories with a signed byte of -1, after 512 KB of `FF`: the
/// reader takes a signed byte for the file's first byte, 73, where the
/// `FF` bytes read as a directory of 65 535 entries of a type past 13, 8
/// bytes each, for each of the 192 pointers.
Uint8List _signedBytePages() {
  const filler = 524400;
  const first = 8 + filler;
  const size = 2 + 11 * 12 + 4;
  return Uint8List.fromList([
    ..._tiffHeader(first),
    ...List.filled(filler, 0xFF),
    for (var i = 0; i < 64; i++)
      ..._ifd([
        (256, 4, 1, _le32(1)),
        (257, 4, 1, _le32(1)),
        (258, 3, 1, _le32(8)),
        (259, 3, 1, _le32(1)),
        (262, 3, 1, _le32(1)),
        (273, 4, 1, _le32(8)),
        (278, 4, 1, _le32(1)),
        (279, 4, 1, _le32(1)),
        for (final tag in const [0x8769, 0xa005, 0x8825])
          (tag, 6, 1, const [0xFF, 0, 0, 0]),
      ], next: i == 63 ? 0 : first + (i + 1) * size),
  ]);
}
