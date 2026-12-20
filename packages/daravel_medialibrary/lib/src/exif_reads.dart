/// What `package:image`'s EXIF reader reads from the EXIF of a JPEG, for
/// the checks made before decoding. Not exported: the conversion's own,
/// tested by its own tests.
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// The bytes of a value of each type, as `package:image` 4.13.1 reads them
/// (`ifdValueTypeSize`); a type past 13 is not read.
const List<int> _typeSizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4];

/// The EXIF, interoperability and GPS directories the reader follows from
/// each directory it holds, in its order.
const List<int> _subDirectoryTags = [0x8769, 0xa005, 0x8825];

/// What the reader reads at most in the values of one EXIF block
/// (`ExifData._maxValueBytes`).
const int _maxValueBytes = 16 * 1024 * 1024;

/// What the EXIF reads of a file have read so far, all of its streams
/// together (a JPEG file is one, a JPEG-compressed TIFF has one in each
/// tile).
final class ExifTally {
  /// Counts what is read until more than [maxEntries] entries are.
  ExifTally({required this.maxEntries});

  /// The most entries the reads may read; reading stops past it.
  final int maxEntries;

  /// The directory entries read: of the directories each block chains,
  /// and of the EXIF, GPS and interoperability directories each reads
  /// again from every directory the stream holds.
  int entries = 0;

  /// The bytes of the directories read (12 an entry in its block, a few
  /// more a directory) and of their values of more than 4 bytes.
  int structure = 0;

  /// The bytes of the blocks read: what the values of more than 4 bytes
  /// are read from.
  int held = 0;

  /// Whether reading stopped past [maxEntries] entries.
  bool get over => entries > maxEntries;
}

/// Thrown inside [ExifReads.read] once the tally is past its entries.
final class _Over implements Exception {
  const _Over();
}

/// The EXIF reader of one JPEG stream (`JpegData.exif`, one `ExifData`
/// for the stream): each APP1 segment of EXIF calls [read], as
/// `ExifData.read` runs on the block.
///
/// The model follows the reader as it runs in `package:image` 4.13.1:
///
/// - The directories chained from the header (at most 64, each offset
///   once), each read only when its 2-byte count and its entries fit in
///   the block; a directory whose entries run off the bytes is not kept,
///   and ends the chain.
/// - Each entry as `_readEntry` leaves the read position: 12 bytes on,
///   but only 8 for a type past 13, a value that would bring the block's
///   values past 16 MiB, or a value of up to 4 bytes that does not fit in
///   the block; at the value's position for a larger value that does not
///   fit. Values are read only when they fit in the block.
/// - The directories are kept between blocks: those a block reads replace
///   the ones of the same rank, and the others stay. After its chain, each
///   block reads, from every directory the stream holds, the EXIF,
///   interoperability and GPS directory its last value of those tags
///   points at, from the block's own start: with no count check, to the
///   end of the bytes (not of the block).
/// - The first value of such a tag as `IfdValue.toInt` gives it: an
///   integer type's first value (none: the directory is passed over), a
///   rational's quotient (0 when divided by 0), a signed one for the
///   signed types and for an IFD offset, and 0 for ASCII, UNDEFINED,
///   FLOAT and DOUBLE.
///
/// Every entry read counts in the [ExifTally], so a file of many small
/// blocks that each read the same directories again counts each time.
/// Reading stops once the tally is past its entries.
final class ExifReads {
  /// The reader of a stream in [bytes], counting in [tally].
  ExifReads(this.bytes, this.tally);

  /// The bytes the reader reads in: the whole JPEG stream.
  final Uint8List bytes;

  /// Where the reads count.
  final ExifTally tally;

  /// The entries this stream's reads read.
  int entries = 0;

  /// The directories the reader holds, by rank: for each, the last value
  /// (as [_firstValue] gives it; null when there is none) of each of the
  /// [_subDirectoryTags] it holds.
  final List<Map<int, int?>> _directories = [];

  late bool _little;
  late int _block;
  late int _end;
  int _valueBytes = 0;

  /// Reads the EXIF whose TIFF header is at [block], in a segment whose
  /// block ends at [end] (which may come before [block]: the reader reads
  /// past a short block). Stops once the tally is past its entries. A
  /// header cut off by the end of the bytes reads nothing (the reader
  /// throws, and so does the decoding).
  void read(int block, int end) {
    if (block + 8 > bytes.length) {
      return;
    }
    final order = (bytes[block] << 8) | bytes[block + 1];
    if (order != 0x4949 && order != 0x4d4d) {
      return;
    }
    _little = order == 0x4949;
    if (_u16(block + 2) != 42) {
      return;
    }
    _block = block;
    _end = end;
    _valueBytes = 0;
    tally.held += math.max(0, end - block);
    try {
      _chain(_u32(block + 4));
      for (final directory in _directories) {
        for (final tag in _subDirectoryTags) {
          if (!directory.containsKey(tag)) {
            continue;
          }
          final offset = directory[tag];
          if (offset != null) {
            _subDirectory(block + offset);
          }
        }
      }
    } on _Over {
      return;
    }
  }

  /// The directories chained from the first, at [first] from the block.
  void _chain(int first) {
    var next = first;
    var rank = 0;
    final visited = <int>{};
    while (next > 0 && rank < 64 && visited.add(next)) {
      var at = _block + next;
      if (_end - at < 2) {
        return;
      }
      final count = _u16(at);
      at += 2;
      if (count * 12 > _end - at) {
        return;
      }
      tally.structure += 6;
      final directory = <int, int?>{};
      for (var i = 0; i < count; i++) {
        final entry = _entry(at, directory);
        if (entry < 0) {
          return;
        }
        at = entry;
      }
      if (rank < _directories.length) {
        _directories[rank] = directory;
      } else {
        _directories.add(directory);
      }
      rank++;
      if (at < 0 || at + 4 > bytes.length) {
        return;
      }
      next = _u32(at);
    }
  }

  /// A directory that the reader reads with no count check, at [at].
  void _subDirectory(int at) {
    if (at < 0 || at + 2 > bytes.length) {
      return;
    }
    final count = _u16(at);
    if (at >= _block && at + 2 <= _end) {
      tally.structure += 2;
    }
    var position = at + 2;
    for (var i = 0; i < count; i++) {
      position = _entry(position, null);
      if (position < 0) {
        return;
      }
    }
  }

  /// Reads the entry at [at], keeping the value of a sub-directory tag in
  /// [directory]; returns where the reader is left, or -1 when it throws
  /// (the entry runs off the bytes).
  int _entry(int at, Map<int, int?>? directory) {
    final n = bytes.length;
    if (at < 0 || at + 8 > n) {
      return -1;
    }
    entries++;
    if (at >= _block && at + 12 <= _end) {
      // An entry outside the block counts in the entries alone.
      tally.structure += 12;
    }
    if (++tally.entries > tally.maxEntries) {
      throw const _Over();
    }
    final tag = _u16(at);
    final type = _u16(at + 2);
    final count = _u32(at + 4);
    var position = at + 8;
    if (type >= _typeSizes.length) {
      return position;
    }
    final size = count * _typeSizes[type];
    if (_valueBytes + size > _maxValueBytes) {
      return position;
    }
    if (size > 4) {
      if (position + 4 > n) {
        return -1;
      }
      position = _u32(position) + _block;
    }
    if (position + size > _end) {
      return position;
    }
    _valueBytes += size;
    if (size > 4) {
      tally.structure += size;
    }
    if (directory != null &&
        _subDirectoryTags.contains(tag) &&
        type != 0 &&
        (type != 13 || count == 1)) {
      // A value is kept (none for type 0, or an IFD offset of more than
      // one): the last one of the tag counts.
      directory[tag] = _firstValue(position, type, count);
    }
    return at + 12;
  }

  /// The first value of [type] at [at] as `IfdValue.toInt` gives it; null
  /// when it throws (no value).
  int? _firstValue(int at, int type, int count) {
    switch (type) {
      case 2 || 7 || 11 || 12:
        return 0;
    }
    if (count == 0) {
      return null;
    }
    return switch (type) {
      1 => bytes[at],
      6 => bytes[at].toSigned(8),
      3 => _u16(at),
      8 => _u16(at).toSigned(16),
      4 => _u32(at),
      9 || 13 => _u32(at).toSigned(32),
      5 => _u32(at + 4) == 0 ? 0 : _u32(at) ~/ _u32(at + 4),
      10 =>
        _u32(at + 4) == 0
            ? 0
            : _u32(at).toSigned(32) ~/ _u32(at + 4).toSigned(32),
      _ => null,
    };
  }

  int _u16(int at) => _little
      ? bytes[at] | (bytes[at + 1] << 8)
      : (bytes[at] << 8) | bytes[at + 1];

  int _u32(int at) => _little
      ? bytes[at] |
            (bytes[at + 1] << 8) |
            (bytes[at + 2] << 16) |
            (bytes[at + 3] << 24)
      : (bytes[at] << 24) |
            (bytes[at + 1] << 16) |
            (bytes[at + 2] << 8) |
            bytes[at + 3];
}
