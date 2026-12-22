import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_medialibrary/src/exif_reads.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// Where the TIFF header starts in the bytes of these tests: 100 bytes of
/// zeros come before it, so an offset may point back before the block.
const _block = 100;

/// A little-endian buffer of [size] zero bytes with a TIFF header at
/// [_block] whose first directory is at [first] from it.
ByteData _buffer(int size, {int first = 8}) => ByteData(size)
  ..setUint16(_block, 0x4949)
  ..setUint16(_block + 2, 42, Endian.little)
  ..setUint32(_block + 4, first, Endian.little);

/// Writes a directory of [entries] (tag, type, count, the 4 bytes of the
/// value or offset as an integer) at [at] from the block, and [next].
void _directory(
  ByteData data,
  int at,
  List<(int, int, int, int)> entries, {
  int next = 0,
}) {
  var offset = _block + at;
  data.setUint16(offset, entries.length, Endian.little);
  offset += 2;
  for (final (tag, type, count, value) in entries) {
    data
      ..setUint16(offset, tag, Endian.little)
      ..setUint16(offset + 2, type, Endian.little)
      ..setUint32(offset + 4, count, Endian.little)
      ..setUint32(offset + 8, value, Endian.little);
    offset += 12;
  }
  data.setUint32(offset, next, Endian.little);
}

/// Three entries of a SHORT each at [at] from the block: a directory the
/// reader may be pointed at.
void _three(ByteData data, int at) => _directory(data, at, [
  (0x0100, 3, 1, 1),
  (0x0101, 3, 1, 1),
  (0x0102, 3, 1, 1),
]);

/// What package:image's EXIF reader holds after reading: for each of its
/// directories, its tags, and the tags of each of its sub-directories by
/// name, sorted.
List<Map<String, List<int>>> _held(img.ExifData exif) => [
  for (final directory in exif.directories.values)
    {
      'tags': directory.keys.toList()..sort(),
      for (final MapEntry(:key, :value) in directory.sub.directories.entries)
        key: value.keys.toList()..sort(),
    },
];

/// The same, as the model keeps it.
List<Map<String, List<int>>> _kept(ExifReads reads) => [
  for (final (:tags, :subs) in reads.recorded)
    {
      'tags': tags.toList()..sort(),
      for (final MapEntry(:key, :value) in subs.entries)
        key: value.toList()..sort(),
    },
];

/// How package:image's reader is handed the EXIF.
enum _Kind {
  /// Each APP1 segment of a JPEG stream: a block of the stream's bytes.
  app1,

  /// A TIFF file: the file's bytes, read from their start.
  tiff,

  /// A WebP's EXIF chunk: a list of its code units, not a `Uint8List`.
  webp,
}

/// Reads the EXIF [blocks] of [bytes] (where each TIFF header starts, and
/// where its block ends) with the model and with package:image's reader,
/// as `JpegData` hands it each block (`Exif\0\0` read), and expects them
/// to hold the same; the decoding fails where the reader throws, and
/// nothing after it is read. Returns the model, and the reader. As [kind]
/// says, [bytes] may be read instead as one block from their start, as
/// TiffDecoder and WebPDecoder hand them to the reader.
(ExifReads, img.ExifData) _both(
  Uint8List bytes,
  List<(int, int)> blocks, {
  ExifTally? tally,
  _Kind kind = _Kind.app1,
}) {
  final reads = ExifReads(
    bytes,
    tally ?? ExifTally(maxEntries: 1 << 30),
    record: true,
    signedByteOfValue: kind == _Kind.webp,
  );
  final exif = img.ExifData();
  if (kind != _Kind.app1) {
    reads.read(0, bytes.length);
    try {
      exif.read(
        img.InputBuffer(
          kind == _Kind.webp ? String.fromCharCodes(bytes).codeUnits : bytes,
        ),
      );
    } on Object {
      // The decoding fails.
    }
    expect(_kept(reads), _held(exif));
    return (reads, exif);
  }
  for (final (tiff, end) in blocks) {
    reads.read(tiff, end);
    final block = img.InputBuffer(
      bytes,
      offset: tiff - 6,
      length: end - (tiff - 6),
    )..skip(6);
    try {
      exif.read(block);
    } on Object {
      break;
    }
  }
  expect(_kept(reads), _held(exif));
  return (reads, exif);
}

/// The entries and sub-directory attempts one read of [data] makes, the
/// block ending at [end] from the block's start (the end of the bytes by
/// default); the model is held to package:image's reader on the way.
int _entries(ByteData data, {int? end}) {
  final bytes = data.buffer.asUint8List();
  final (reads, _) = _both(bytes, [
    (_block, end == null ? bytes.length : _block + end),
  ]);
  return reads.entries;
}

/// The tags package:image's reader holds in the EXIF directory of its
/// first directory, after one read of [data].
List<int> _exifTags(ByteData data, {int? end}) {
  final bytes = data.buffer.asUint8List();
  final (_, exif) = _both(bytes, [
    (_block, end == null ? bytes.length : _block + end),
  ]);
  final sub = exif.directories['ifd0']?.sub.directories['exif'];
  return sub == null ? const [] : (sub.keys.toList()..sort());
}

const _planted = [0x0100, 0x0101, 0x0102];

void main() {
  group('the offset of an EXIF, GPS or interoperability directory is the '
      'first value as IfdValue.toInt gives it', () {
    // The directory at 240 from the block, or at 20 from the start of the
    // bytes (80 back from the block), holds three entries: the pointer's
    // entry, the attempt at its directory and those three make 5. Nothing
    // is at 176.
    ByteData pointing(int type, int count, int value) {
      final data = _buffer(600);
      _directory(data, 8, [(0x8769, type, count, value)]);
      _three(data, 240);
      _directory(data, -80, [
        (0x0100, 3, 1, 1),
        (0x0101, 3, 1, 1),
        (0x0102, 3, 1, 1),
      ]);
      return data;
    }

    test('unsigned integers', () {
      for (final type in [1, 3, 4]) {
        expect(_entries(pointing(type, 1, 240)), 5, reason: '$type');
        expect(_exifTags(pointing(type, 1, 240)), _planted, reason: '$type');
      }
    });

    test('signed integers, an IFD offset among them, point back', () {
      for (final (type, value) in const [
        (8, 0xFFB0),
        (9, 0xFFFFFFB0),
        (13, 0xFFFFFFB0),
      ]) {
        expect(_entries(pointing(type, 1, value)), 5, reason: '$type');
        expect(_exifTags(pointing(type, 1, value)), _planted, reason: '$type');
      }
      // An IFD offset of more than one value is no value, whatever its
      // first.
      final two = pointing(13, 2, 300)
        ..setUint32(_block + 300, 240, Endian.little);
      expect(_entries(two), 1);
      expect(_exifTags(two), isEmpty);
    });

    test('a signed byte is the first byte of the buffer behind the bytes, '
        'whatever the value', () {
      // The buffer's first byte, 0xB0, is -80; the value, 240, is not
      // read.
      final back = pointing(6, 1, 240)..setUint8(0, 0xB0);
      expect(_entries(back), 5);
      expect(_exifTags(back), _planted);
      // 0: the header read as a directory.
      expect(_exifTags(pointing(6, 1, 240)), isNot(_planted));
      expect(_entries(pointing(6, 1, 240)), 3);
      // A view of a larger buffer: its first byte, not the view's.
      final whole = Uint8List(700)..[0] = 0xB0;
      whole.setRange(100, 700, pointing(6, 1, 240).buffer.asUint8List());
      final view = Uint8List.sublistView(whole, 100);
      final (reads, exif) = _both(view, [(_block, view.length)]);
      expect(reads.entries, 5);
      expect(exif.directories['ifd0']!.sub.directories['exif']!.keys, _planted);
      // No value, no directory.
      expect(_entries(pointing(6, 0, 240)), 2);
    });

    test('rationals divide, and one divided by 0 is 0', () {
      ByteData rational(int type, int numerator, int denominator) =>
          pointing(type, 1, 300)
            ..setUint32(_block + 300, numerator, Endian.little)
            ..setUint32(_block + 304, denominator, Endian.little);
      expect(_entries(rational(5, 480, 2)), 5);
      expect(_exifTags(rational(5, 480, 2)), _planted);
      expect(_entries(rational(10, -160 & 0xFFFFFFFF, 2)), 5);
      expect(_exifTags(rational(10, -160 & 0xFFFFFFFF, 2)), _planted);
      // 0: the header read as a directory, of 0x4949 entries, whose first
      // (a value of 128 KB at an offset past the bytes) leaves the reader
      // past them: 3.
      expect(_entries(rational(5, 320, 0)), 3);
      expect(_entries(rational(10, 320, 0)), 3);
    });

    test('a later entry of the tag with no value keeps the earlier one', () {
      final data = _buffer(600);
      _directory(data, 8, [(0x8769, 4, 1, 240), (0x8769, 0, 1, 0)]);
      _three(data, 240);
      expect(_entries(data), 6);
      expect(_exifTags(data), _planted);
    });

    test('ASCII, UNDEFINED, FLOAT and DOUBLE are 0: the header read as a '
        'directory', () {
      for (final type in [2, 7, 11, 12]) {
        expect(_entries(pointing(type, 1, 240)), 3, reason: '$type');
      }
      // ASCII of no character is 0 too.
      expect(_entries(pointing(2, 0, 240)), 3);
    });

    test('an integer of no value is an attempt that reads nothing, and type '
        '0 no attempt', () {
      expect(_entries(pointing(3, 0, 240)), 2);
      expect(_entries(pointing(0, 1, 240)), 1);
    });
  });

  group('a TIFF file and a WebP\'s EXIF are one block each, from their '
      'start', () {
    // A TIFF header at 0, its directory at 8 pointing its EXIF directory
    // with a signed byte of 0x78 (120): three entries at 73 (the first
    // byte, I), two others at 120.
    Uint8List signed() {
      final data = ByteData(400)
        ..setUint16(0, 0x4949)
        ..setUint16(2, 42, Endian.little)
        ..setUint32(4, 8, Endian.little)
        ..setUint16(8, 1, Endian.little)
        ..setUint16(10, 0x8769, Endian.little)
        ..setUint16(12, 6, Endian.little)
        ..setUint32(14, 1, Endian.little)
        ..setUint8(18, 0x78);
      for (final (at, tags) in const [
        (73, [0x0100, 0x0101, 0x0102]),
        (120, [0x0200, 0x0201]),
      ]) {
        data.setUint16(at, tags.length, Endian.little);
        for (final (i, tag) in tags.indexed) {
          data
            ..setUint16(at + 2 + 12 * i, tag, Endian.little)
            ..setUint16(at + 4 + 12 * i, 3, Endian.little)
            ..setUint32(at + 6 + 12 * i, 1, Endian.little);
        }
      }
      return data.buffer.asUint8List();
    }

    test('a signed byte in a TIFF file is its first byte', () {
      final (reads, exif) = _both(signed(), const [], kind: _Kind.tiff);
      expect(exif.directories['ifd0']!.sub.directories['exif']!.keys, _planted);
      // The pointer, the attempt and the three at 73.
      expect(reads.entries, 5);
    });

    test("a signed byte in a WebP's EXIF is the value's own", () {
      final (reads, exif) = _both(signed(), const [], kind: _Kind.webp);
      expect(exif.directories['ifd0']!.sub.directories['exif']!.keys, [
        0x0200,
        0x0201,
      ]);
      expect(reads.entries, 4);
    });
  });

  group('each entry leaves the reader where _readEntry does', () {
    test('8 bytes on after a type past 13', () {
      final data = _buffer(600);
      _directory(data, 8, [(0x9999, 0xFFFF, 0, 0), (0, 0, 0, 0)]);
      // The second entry, read 8 bytes after the first.
      data
        ..setUint16(_block + 18, 0x8769, Endian.little)
        ..setUint16(_block + 20, 4, Endian.little)
        ..setUint32(_block + 22, 1, Endian.little)
        ..setUint32(_block + 26, 160, Endian.little);
      _three(data, 160);
      expect(_entries(data), 6);
      expect(_exifTags(data), _planted);
    });

    test('8 bytes on after a value past the 16 MiB of a block', () {
      final data = _buffer(600);
      _directory(data, 8, [(0x9999, 5, 3 << 20, 0), (0, 0, 0, 0)]);
      data
        ..setUint16(_block + 18, 0x8769, Endian.little)
        ..setUint16(_block + 20, 4, Endian.little)
        ..setUint32(_block + 22, 1, Endian.little)
        ..setUint32(_block + 26, 160, Endian.little);
      _three(data, 160);
      expect(_entries(data), 6);
      expect(_exifTags(data), _planted);
    });

    test('at the value of more than 4 bytes that does not fit', () {
      // A block of 300 bytes in more: a RATIONAL of two at 290 does not
      // fit, and the reader reads the next entry there.
      final data = _buffer(600);
      _directory(data, 8, [(0x9999, 5, 2, 290), (0, 0, 0, 0)]);
      data
        ..setUint16(_block + 290, 0x8769, Endian.little)
        ..setUint16(_block + 292, 3, Endian.little)
        ..setUint32(_block + 294, 1, Endian.little)
        ..setUint16(_block + 298, 160, Endian.little);
      _three(data, 160);
      expect(_entries(data, end: 300), 6);
      expect(_exifTags(data, end: 300), _planted);
    });

    test('8 bytes on after a value of up to 4 bytes that does not fit', () {
      // A directory past the block: its first entry's value is past it,
      // so the second is read 8 bytes on, the last that fits in the bytes.
      final data = _buffer(_block + 418);
      _directory(data, 8, [(0x8769, 4, 1, 400)]);
      data.setUint16(_block + 400, 2, Endian.little);
      expect(_entries(data, end: 300), 4);
    });
  });

  group('the directories', () {
    test('a chained directory whose entries do not fit in the block is not '
        'read', () {
      final data = _buffer(600);
      _directory(data, 8, [(0x8769, 4, 1, 160)]);
      _three(data, 160);
      // Its EXIF directory is read all the same, past the block.
      expect(_entries(data, end: 22), 5);
      // Its entries are read past the block, but none of their values.
      expect(_exifTags(data, end: 22), isEmpty);
      expect(_entries(data, end: 21), 0);
    });

    test('a chained directory whose entries run off the bytes is not kept', () {
      final data = _buffer(600);
      _directory(data, 8, [
        (0x8769, 4, 1, 160),
        (0x9999, 5, 2, 0x7FFFFFF0),
        (0, 0, 0, 0),
      ]);
      _three(data, 160);
      expect(_entries(data), 2);
    });

    test(
      'an EXIF directory is read to the end of the bytes, past the block',
      () {
        final data = _buffer(600);
        _directory(data, 8, [(0x8769, 4, 1, 400)]);
        _three(data, 400);
        expect(_entries(data, end: 100), 5);
        // Its entries are read, but none of their values, past the block.
        expect(_exifTags(data, end: 100), isEmpty);
      },
    );

    test('are kept between blocks, the ranks a block reads replaced', () {
      final data = _buffer(1200);
      _directory(data, 8, [(0x8769, 4, 1, 160)]);
      _three(data, 160);
      // A header alone at 600 from the block, three entries 160 on.
      data
        ..setUint16(_block + 600, 0x4949)
        ..setUint16(_block + 602, 42, Endian.little);
      _three(data, 760);
      final bytes = data.buffer.asUint8List();
      expect(_both(bytes, [(_block, bytes.length)]).$1.entries, 5);
      final (reads, exif) = _both(bytes, [
        (_block, bytes.length),
        (_block + 600, bytes.length),
      ]);
      expect(reads.entries, 9);
      expect(
        exif.directories['ifd0']!.sub.directories['exif']!.keys,
        hasLength(3),
      );
      // A block of its own directory, without the tag, replaces it.
      _directory(data, 608, [(0x0100, 3, 1, 1)]);
      data.setUint32(_block + 604, 8, Endian.little);
      final (again, _) = _both(bytes, [
        (_block, bytes.length),
        (_block + 600, bytes.length),
      ]);
      expect(again.entries, 6);
    });

    test('a block makes no attempt, and gathers none, while no directory '
        'held has a sub-directory tag', () {
      // 64 empty directories, then blocks of one: the attempts are not
      // gathered again for each.
      final data = _buffer(1200);
      for (var i = 0; i < 64; i++) {
        _directory(data, 8 + 6 * i, const [], next: i == 63 ? 0 : 14 + 6 * i);
      }
      data
        ..setUint16(_block + 600, 0x4949)
        ..setUint16(_block + 602, 42, Endian.little)
        ..setUint32(_block + 604, 8, Endian.little);
      _directory(data, 608, const []);
      final bytes = data.buffer.asUint8List();
      final (reads, _) = _both(bytes, [
        (_block, bytes.length),
        for (var i = 0; i < 100; i++) (_block + 600, bytes.length),
      ]);
      expect(reads.entries, 0);
      expect(reads.gathered, 0);
      // One directory with the tag: each block gathers them all again.
      _directory(data, 608, [(0x8769, 4, 1, 0)]);
      final (again, _) = _both(bytes, [
        (_block, bytes.length),
        for (var i = 0; i < 100; i++) (_block + 600, bytes.length),
      ]);
      expect(again.gathered, 100 * 64);
      // A directory with the tag, replaced by one without: none after.
      final replaced = _buffer(1200);
      _directory(replaced, 8, [(0x8769, 4, 1, 300)]);
      replaced
        ..setUint16(_block + 600, 0x4949)
        ..setUint16(_block + 602, 42, Endian.little)
        ..setUint32(_block + 604, 8, Endian.little);
      _directory(replaced, 608, const []);
      final both = replaced.buffer.asUint8List();
      final (last, _) = _both(both, [
        (_block, both.length),
        for (var i = 0; i < 100; i++) (_block + 600, both.length),
      ]);
      expect(last.entries, 2);
      expect(last.gathered, 1);
    });

    test('the values of each block count up to 16 MiB', () {
      // 1 000 RATIONAL entries of 12 KB, all of the same: 12 MB a block.
      final data = _buffer(_block + 12100 + 12 * 1024 + 8);
      _directory(data, 8, [
        for (var i = 0; i < 1000; i++) (0x1000 + i, 5, 1536, 12100),
      ]);
      final bytes = data.buffer.asUint8List();
      final tally = ExifTally(maxEntries: 1 << 30);
      ExifReads(bytes, tally)
        ..read(_block, bytes.length)
        ..read(_block, bytes.length);
      expect(tally.structure, greaterThan(2 * 1000 * 12288));
    });

    test('reading stops past the entries of the tally', () {
      final data = _buffer(600);
      _directory(data, 8, [(0x8769, 4, 1, 160)]);
      _three(data, 160);
      final tally = ExifTally(maxEntries: 3);
      ExifReads(data.buffer.asUint8List(), tally).read(_block, 600);
      expect(tally.over, isTrue);
      expect(tally.entries, 4);
    });
  });

  test('random EXIF blocks are read as package:image reads them (a seeded '
      'differential test)', () {
    final random = Random(421);
    const sub = [0x8769, 0xa005, 0x8825];
    int pick(List<int> choices) => choices[random.nextInt(choices.length)];
    final watch = Stopwatch()..start();
    var cases = 0;
    var followed = 0;
    while (watch.elapsed < const Duration(seconds: 3) && cases < 20000) {
      cases++;
      final n = 32 + random.nextInt(1200);
      // Now and then a view of a larger buffer, whose first byte is not the
      // view's; a TIFF file or a WebP's EXIF now and then, one block from
      // the start.
      final prefix = random.nextInt(3) == 0 ? 1 + random.nextInt(64) : 0;
      final whole = Uint8List(prefix + n)..[0] = random.nextInt(256);
      final bytes = Uint8List.sublistView(whole, prefix);
      final data = ByteData.sublistView(bytes);
      final kind = switch (random.nextInt(6)) {
        0 => _Kind.tiff,
        1 => _Kind.webp,
        _ => _Kind.app1,
      };
      if (random.nextInt(4) == 0) {
        for (var i = 0; i < n; i++) {
          bytes[i] = random.nextInt(256);
        }
      }
      bytes[0] = random.nextInt(256);
      final blocks = <(int, int)>[];
      for (var b = kind == _Kind.app1 ? 1 + random.nextInt(3) : 1; b > 0; b--) {
        final segment = random.nextInt(n - 6);
        final tiff = kind == _Kind.app1 ? segment + 6 : 0;
        // A short block now and then: it ends before its header.
        final end = switch (random.nextInt(5)) {
          _ when kind != _Kind.app1 => n,
          0 => segment + random.nextInt(7),
          1 || 2 || 3 => n,
          _ => tiff + random.nextInt(n - tiff + 1),
        };
        blocks.add((tiff, min(end, n)));
        final endian = random.nextBool() ? Endian.little : Endian.big;
        void u16(int at, int value) {
          if (at >= 0 && at + 2 <= n) {
            data.setUint16(at, value & 0xFFFF, endian);
          }
        }

        void u32(int at, int value) {
          if (at >= 0 && at + 4 <= n) {
            data.setUint32(at, value & 0xFFFFFFFF, endian);
          }
        }

        // An offset from the header: in the bytes, before the block, past
        // them, or anything.
        int offset() => switch (random.nextInt(6)) {
          0 => random.nextInt(n) - tiff,
          1 || 2 => random.nextInt(n - tiff + 1),
          3 => n - tiff + random.nextInt(64),
          4 => random.nextInt(1 << 32),
          _ => 8 + random.nextInt(64),
        };
        if (random.nextInt(20) > 0 && tiff + 8 <= n) {
          if (endian == Endian.little) {
            bytes[tiff] = bytes[tiff + 1] = 0x49;
          } else {
            bytes[tiff] = bytes[tiff + 1] = 0x4d;
          }
          u16(tiff + 2, random.nextInt(20) == 0 ? 43 : 42);
          u32(tiff + 4, random.nextInt(4) > 0 ? 8 : offset());
        }
        for (var d = 1 + random.nextInt(3); d > 0; d--) {
          final at = tiff + (d == 1 && random.nextInt(4) > 0 ? 8 : offset());
          final count = random.nextInt(10) == 0
              ? random.nextInt(1 << 16)
              : 1 + random.nextInt(7);
          u16(at, count);
          for (var e = 0; e < min(count, 12); e++) {
            final entry = at + 2 + 12 * e;
            // Mostly sub-directory tags of an integer type, one value.
            final pointer = random.nextInt(3) > 0;
            final plain = random.nextInt(3) == 0;
            u16(entry, pointer ? pick(sub) : random.nextInt(1 << 16));
            u16(
              entry + 2,
              plain
                  ? (random.nextInt(12) == 0 ? 0xFFFF : random.nextInt(16))
                  : pick(const [1, 3, 4, 4, 6, 8, 9, 13, 5, 10]),
            );
            u32(
              entry + 4,
              plain
                  ? pick([
                      0,
                      1,
                      2,
                      4,
                      random.nextInt(64),
                      random.nextInt(1 << 32),
                    ])
                  : pick(const [1, 1, 1, 0, 2]),
            );
            u32(entry + 8, offset());
          }
          u32(at + 2 + 12 * min(count, 12), random.nextBool() ? 0 : offset());
        }
      }
      final (_, exif) = _both(bytes, blocks, kind: kind);
      if (exif.directories.values.any((d) => d.sub.directories.isNotEmpty)) {
        followed++;
      }
    }
    // Enough of them, and a good part following a sub-directory.
    expect(cases, greaterThan(500));
    expect(followed, greaterThan(cases ~/ 40));
    printOnFailure('$cases cases, $followed following a sub-directory');
  });
}
