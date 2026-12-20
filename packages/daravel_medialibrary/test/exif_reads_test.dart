import 'dart:typed_data';

import 'package:daravel_medialibrary/src/exif_reads.dart';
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

/// The entries one read of [data] reads, the block ending at [end] from
/// the block's start (the end of the bytes by default).
int _entries(ByteData data, {int? end}) {
  final reads = ExifReads(
    data.buffer.asUint8List(),
    ExifTally(maxEntries: 1 << 30),
  );
  reads.read(_block, end == null ? data.lengthInBytes : _block + end);
  return reads.entries;
}

void main() {
  group('the offset of an EXIF, GPS or interoperability directory is the '
      'first value as IfdValue.toInt gives it', () {
    // The directory at 240 from the block, or at 20 from the start of the
    // bytes (80 back from the block), holds three entries: the pointer's
    // directory and those three make 4. Nothing is at 176, where -80 read
    // as an unsigned byte would point.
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
      expect(_entries(pointing(1, 1, 240)), 4); // BYTE
      expect(_entries(pointing(3, 1, 240)), 4); // SHORT
      expect(_entries(pointing(4, 1, 240)), 4); // LONG
    });

    test('signed integers, an IFD offset among them, point back', () {
      expect(_entries(pointing(6, 1, 0xB0)), 4); // SBYTE -80
      expect(_entries(pointing(8, 1, 0xFFB0)), 4); // SSHORT -80
      expect(_entries(pointing(9, 1, 0xFFFFFFB0)), 4); // SLONG -80
      expect(_entries(pointing(13, 1, 0xFFFFFFB0)), 4); // IFD -80
      // An IFD offset of more than one value is no value, whatever its
      // first.
      expect(
        _entries(
          pointing(13, 2, 300)..setUint32(_block + 300, 240, Endian.little),
        ),
        1,
      );
    });

    test('rationals divide, and one divided by 0 is 0', () {
      ByteData rational(int type, int numerator, int denominator) =>
          pointing(type, 1, 300)
            ..setUint32(_block + 300, numerator, Endian.little)
            ..setUint32(_block + 304, denominator, Endian.little);
      expect(_entries(rational(5, 480, 2)), 4);
      expect(_entries(rational(10, -160 & 0xFFFFFFFF, 2)), 4);
      // 0: the header read as a directory, of 0x4949 entries, whose first
      // (a value of 128 KB at an offset past the bytes) leaves the reader
      // past them: 2.
      expect(_entries(rational(5, 320, 0)), 2);
      expect(_entries(rational(10, 320, 0)), 2);
    });

    test('a later entry of the tag with no value keeps the earlier one', () {
      final data = _buffer(600);
      _directory(data, 8, [(0x8769, 4, 1, 240), (0x8769, 0, 1, 0)]);
      _three(data, 240);
      expect(_entries(data), 5);
    });

    test('ASCII, UNDEFINED, FLOAT and DOUBLE are 0: the header read as a '
        'directory', () {
      for (final type in [2, 7, 11, 12]) {
        expect(_entries(pointing(type, 1, 240)), 2, reason: '$type');
      }
      // ASCII of no character is 0 too.
      expect(_entries(pointing(2, 0, 240)), 2);
    });

    test('an integer of no value, and type 0, point nowhere', () {
      expect(_entries(pointing(3, 0, 240)), 1);
      expect(_entries(pointing(0, 1, 240)), 1);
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
      expect(_entries(data), 5);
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
      expect(_entries(data), 5);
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
      expect(_entries(data, end: 300), 5);
    });

    test('8 bytes on after a value of up to 4 bytes that does not fit', () {
      // A directory past the block: its first entry's value is past it,
      // so the second is read 8 bytes on, the last that fits in the bytes.
      final data = _buffer(_block + 418);
      _directory(data, 8, [(0x8769, 4, 1, 400)]);
      data.setUint16(_block + 400, 2, Endian.little);
      expect(_entries(data, end: 300), 3);
    });
  });

  group('the directories', () {
    test('a chained directory whose entries do not fit in the block is not '
        'read', () {
      final data = _buffer(600);
      _directory(data, 8, [(0x8769, 4, 1, 160)]);
      _three(data, 160);
      // Its EXIF directory is read all the same, past the block.
      expect(_entries(data, end: 22), 4);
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
        expect(_entries(data, end: 100), 4);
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
      final tally = ExifTally(maxEntries: 1 << 30);
      final reads = ExifReads(bytes, tally)..read(_block, bytes.length);
      expect(reads.entries, 4);
      reads.read(_block + 600, bytes.length);
      expect(reads.entries, 7);
      // A block of its own directory, without the tag, replaces it.
      _directory(data, 608, [(0x0100, 3, 1, 1)]);
      data.setUint32(_block + 604, 8, Endian.little);
      final again = ExifReads(bytes, ExifTally(maxEntries: 1 << 30))
        ..read(_block, bytes.length)
        ..read(_block + 600, bytes.length);
      expect(again.entries, 5);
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
      final tally = ExifTally(maxEntries: 2);
      ExifReads(data.buffer.asUint8List(), tally).read(_block, 600);
      expect(tally.over, isTrue);
      expect(tally.entries, 3);
    });
  });
}
