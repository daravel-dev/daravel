import 'dart:convert';
import 'dart:typed_data';

import 'zip.dart';

/// A malformed legacy `.xls` workbook: its OLE2 compound file or its
/// BIFF8 records cannot be read.
final class XlsFormatException implements Exception {
  /// A malformed `.xls` file: [message].
  const XlsFormatException(this.message);

  /// What is wrong.
  final String message;

  @override
  String toString() => 'XlsFormatException: $message';
}

/// The end of a chain of sectors.
const int _endOfChain = 0xFFFFFFFE;

/// An OLE2 compound file ([MS-CFB]), the container of a legacy `.xls`
/// workbook: the streams at its root, read whole on demand.
///
/// [MS-CFB]: https://learn.microsoft.com/openspecs/windows_protocols/ms-cfb
final class CompoundFile {
  CompoundFile._(
    this._source,
    this._sectorSize,
    this._fat,
    this._entries,
    this._root,
    this._miniCutoff,
    this._miniFatStart,
    this._sectors,
  );

  final RandomAccessSource _source;
  final int _sectorSize;
  final List<int> _fat;

  /// The sectors the file holds: a chain may not go past them, whatever
  /// room the FAT has.
  final int _sectors;
  final List<_Entry> _entries;
  final List<_Entry> _root;
  final int _miniCutoff;
  final int _miniFatStart;

  static const List<int> _signature = [
    0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, //
  ];

  /// Whether [header], the first bytes of a file, starts with the OLE2
  /// signature.
  static bool isCompoundFile(List<int> header) {
    if (header.length < _signature.length) {
      return false;
    }
    for (var i = 0; i < _signature.length; i++) {
      if (header[i] != _signature[i]) {
        return false;
      }
    }
    return true;
  }

  /// Reads the header, the FAT and the directory of the compound file in
  /// [source]; [XlsFormatException] when one of them cannot be read.
  static Future<CompoundFile> open(RandomAccessSource source) async {
    final size = await source.length();
    final header = await source.read(0, 512);
    if (header.length < 512 || !isCompoundFile(header)) {
      throw const XlsFormatException(
        'Not an .xls workbook: the file is not an OLE2 compound file.',
      );
    }
    final fields = ByteData.sublistView(header);
    final shift = fields.getUint16(30, Endian.little);
    if (shift != 9 && shift != 12) {
      throw XlsFormatException('Unknown sector size 2^$shift.');
    }
    final sectorSize = 1 << shift;
    final perSector = sectorSize ~/ 4;
    // Every sector number that can be valid: a chain longer than this
    // loops.
    final sectors = (size - sectorSize) ~/ sectorSize;
    if (sectors <= 0) {
      throw const XlsFormatException('The compound file has no sectors.');
    }
    Future<Uint8List> sector(int index) async {
      if (index < 0 || index >= sectors) {
        throw XlsFormatException('Sector $index is past the end of the file.');
      }
      return source.read((index + 1) * sectorSize, sectorSize);
    }

    // The FAT's sectors: the first 109 listed in the header, the others in
    // the DIFAT's chain, each sector listing perSector - 1 and the next.
    final fatCount = fields.getUint32(44, Endian.little);
    if (fatCount > sectors) {
      throw const XlsFormatException('The FAT is larger than the file.');
    }
    final fatSectors = <int>[
      for (var i = 0; i < 109 && i < fatCount; i++)
        fields.getUint32(76 + i * 4, Endian.little),
    ];
    var difat = fields.getUint32(68, Endian.little);
    for (var read = 0; fatSectors.length < fatCount; read++) {
      if (read > sectors) {
        throw const XlsFormatException('The DIFAT chain loops.');
      }
      final list = ByteData.sublistView(await sector(difat));
      for (var i = 0; i < perSector - 1 && fatSectors.length < fatCount; i++) {
        fatSectors.add(list.getUint32(i * 4, Endian.little));
      }
      difat = list.getUint32(sectorSize - 4, Endian.little);
    }
    final fat = <int>[];
    for (final index in fatSectors) {
      final entries = ByteData.sublistView(await sector(index));
      for (var i = 0; i < perSector; i++) {
        fat.add(entries.getUint32(i * 4, Endian.little));
      }
    }

    // The size below which a stream is in the mini stream: 4096, which
    // the format fixes.
    final miniCutoff = fields.getUint32(56, Endian.little);
    if (miniCutoff != 4096) {
      throw XlsFormatException(
        'The mini stream cutoff is $miniCutoff, not 4096.',
      );
    }
    final file = CompoundFile._(
      source,
      sectorSize,
      fat,
      const [],
      const [],
      miniCutoff,
      fields.getUint32(60, Endian.little),
      sectors,
    );
    // Version 4 stores a stream's size in 64 bits; version 3 may leave
    // garbage in the high half.
    final version4 = fields.getUint16(26, Endian.little) == 4;
    final directory = await file._chain(
      fields.getUint32(48, Endian.little),
      null,
    );
    final entries = <_Entry>[
      for (var at = 0; at + 128 <= directory.length; at += 128)
        _Entry.parse(
          ByteData.sublistView(directory, at, at + 128),
          version4: version4,
        ),
    ];
    if (entries.isEmpty || entries.first.type != 5) {
      throw const XlsFormatException('The compound file has no root entry.');
    }
    // The root's children: a red-black tree of siblings under its child,
    // in order. Walked with a stack of its own: a hostile tree may be as
    // deep as it is long.
    final root = <_Entry>[];
    final seen = <int>{};
    final pending = <int>[];
    void descend(int id) {
      // Down the left links from [id].
      for (var at = id; at >= 0 && at < entries.length && seen.add(at);) {
        pending.add(at);
        at = entries[at].left;
      }
    }

    descend(entries.first.child);
    while (pending.isNotEmpty) {
      final entry = entries[pending.removeLast()];
      root.add(entry);
      descend(entry.right);
    }
    return CompoundFile._(
      source,
      sectorSize,
      fat,
      entries,
      root,
      file._miniCutoff,
      file._miniFatStart,
      sectors,
    );
  }

  /// The names of the streams at the root.
  Set<String> get streamNames => {
    for (final entry in _root)
      if (entry.type == 2) entry.name,
  };

  /// The stream [name] at the root (names compare without case, as the
  /// format does), or null when there is none; [XlsFormatException] past
  /// [maxBytes] or when its sectors cannot be read.
  Future<Uint8List?> stream(String name, {int? maxBytes}) async {
    final wanted = name.toUpperCase();
    final entry = _root
        .where((e) => e.type == 2 && e.name.toUpperCase() == wanted)
        .firstOrNull;
    if (entry == null) {
      return null;
    }
    if (maxBytes != null && entry.size > maxBytes) {
      throw XlsFormatException(
        'The $name stream is larger than $maxBytes bytes.',
      );
    }
    if (entry.size < _miniCutoff) {
      return _miniStream(entry);
    }
    return _chain(entry.start, entry.size);
  }

  /// The sectors of the chain from [start], joined, cut to [size] when
  /// given (all of the chain otherwise). Runs of consecutive sectors are
  /// read at once.
  Future<Uint8List> _chain(int start, int? size) async {
    final out = BytesBuilder(copy: false);
    final sectors = _sectors < _fat.length ? _sectors : _fat.length;
    final visited = Uint8List(sectors);
    var current = start;
    while (current != _endOfChain) {
      if (size != null && out.length >= size) {
        break;
      }
      if (current < 0 || current >= sectors) {
        throw XlsFormatException(
          'Sector $current is not in the FAT or past the end of the file.',
        );
      }
      // The run of consecutive sectors from here, each read once at most.
      var run = 1;
      while (_fat[current + run - 1] == current + run &&
          current + run < sectors &&
          (size == null || out.length + (run + 1) * _sectorSize <= size)) {
        run++;
      }
      for (var i = current; i < current + run; i++) {
        if (visited[i] != 0) {
          throw const XlsFormatException('A chain of sectors loops.');
        }
        visited[i] = 1;
      }
      final bytes = await _source.read(
        (current + 1) * _sectorSize,
        run * _sectorSize,
      );
      if (bytes.length < run * _sectorSize) {
        throw XlsFormatException(
          'Sector $current is past the end of the file.',
        );
      }
      out.add(bytes);
      current = _fat[current + run - 1];
    }
    final all = out.takeBytes();
    if (size == null) {
      return all;
    }
    if (all.length < size) {
      throw const XlsFormatException('A stream ends before its size.');
    }
    return Uint8List.sublistView(all, 0, size);
  }

  /// [entry], held in the mini stream: 64-byte sectors chained by the
  /// mini FAT, inside the root entry's stream.
  Future<Uint8List> _miniStream(_Entry entry) async {
    final root = _entries.first;
    final container = await _chain(root.start, root.size);
    final miniFat = _miniFatStart == _endOfChain
        ? Uint8List(0)
        : await _chain(_miniFatStart, null);
    final links = ByteData.sublistView(miniFat);
    final count = miniFat.length ~/ 4;
    final out = BytesBuilder(copy: false);
    final visited = Uint8List(count);
    var current = entry.start;
    while (out.length < entry.size) {
      if (current < 0 ||
          current >= count ||
          (current + 1) * 64 > container.length) {
        throw XlsFormatException(
          'Mini sector $current is not in the mini FAT.',
        );
      }
      if (visited[current] != 0) {
        throw const XlsFormatException('A chain of mini sectors loops.');
      }
      visited[current] = 1;
      out.add(
        Uint8List.sublistView(container, current * 64, (current + 1) * 64),
      );
      current = links.getUint32(current * 4, Endian.little);
    }
    return Uint8List.sublistView(out.takeBytes(), 0, entry.size);
  }
}

/// A directory entry: 128 bytes.
final class _Entry {
  _Entry(
    this.name,
    this.type,
    this.left,
    this.right,
    this.child,
    this.start,
    this.size,
  );

  factory _Entry.parse(ByteData data, {required bool version4}) {
    final length = data.getUint16(64, Endian.little);
    final units = <int>[
      for (var i = 0; i + 2 < length && i < 62; i += 2)
        data.getUint16(i, Endian.little),
    ];
    int id(int at) {
      final value = data.getUint32(at, Endian.little);
      // NOSTREAM (0xFFFFFFFF) and the other markers: no entry.
      return value >= 0xFFFFFFFA ? -1 : value;
    }

    return _Entry(
      String.fromCharCodes(units),
      data.getUint8(66),
      id(68),
      id(72),
      id(76),
      data.getUint32(116, Endian.little),
      // Version 3 files may leave garbage in the high half: only the low
      // 32 bits count. A size of 2^63 or more reads as negative: as large
      // as can be.
      version4
          ? _orMax(data.getUint64(120, Endian.little))
          : data.getUint32(120, Endian.little),
    );
  }

  static int _orMax(int size) => size < 0 ? 0x7FFFFFFFFFFFFFFF : size;

  final String name;

  /// 1 a storage, 2 a stream, 5 the root.
  final int type;
  final int left;
  final int right;
  final int child;
  final int start;
  final int size;
}

/// The UTF-16LE code units of [bytes] as text.
String utf16le(Uint8List bytes, int offset, int count) {
  final data = ByteData.sublistView(bytes);
  return String.fromCharCodes([
    for (var i = 0; i < count; i++)
      data.getUint16(offset + i * 2, Endian.little),
  ]);
}

/// [bytes] from [offset], [count] of them, each a character (the
/// compressed form of BIFF8 strings: Latin-1).
String latin1Chars(Uint8List bytes, int offset, int count) =>
    latin1.decode(Uint8List.sublistView(bytes, offset, offset + count));
