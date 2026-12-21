// Builds legacy .xls workbooks for tests: BIFF8 records ([MS-XLS]) in the
// Workbook stream of an OLE2 compound file ([MS-CFB]). Written apart from
// the reader, from the specifications, and checked against xlrd when it
// was written.
import 'dart:convert';
import 'dart:typed_data';

/// A record: its [type] and [data].
Uint8List record(int type, List<int> data) {
  final out = Uint8List(4 + data.length);
  ByteData.sublistView(out)
    ..setUint16(0, type, Endian.little)
    ..setUint16(2, data.length, Endian.little);
  out.setRange(4, out.length, data);
  return out;
}

/// Little-endian bytes of [value], [size] of them.
List<int> le(int value, int size) => [
  for (var i = 0; i < size; i++) (value >> (8 * i)) & 0xFF,
];

List<int> float64(double value) =>
    (ByteData(8)..setFloat64(0, value, Endian.little)).buffer.asUint8List();

/// An XLUnicodeString: a 16-bit count, options, the characters (one byte
/// each when they all fit, two otherwise).
List<int> unicodeString(String text, {bool? wide}) {
  final twoBytes = wide ?? text.codeUnits.any((c) => c > 0xFF);
  return [
    ...le(text.length, 2),
    twoBytes ? 1 : 0,
    ...chars(text, wide: twoBytes),
  ];
}

/// The characters of [text], one or two bytes each.
List<int> chars(String text, {required bool wide}) =>
    wide ? [for (final c in text.codeUnits) ...le(c, 2)] : latin1.encode(text);

const int bof = 0x0809;
const int eof = 0x000A;

/// A BOF record of BIFF8 ([version] 0x0600) for the globals (5) or a
/// worksheet (0x10).
Uint8List bofRecord(int kind, {int version = 0x0600}) =>
    record(bof, [...le(version, 2), ...le(kind, 2), ...List.filled(12, 0)]);

Uint8List eofRecord() => record(eof, const []);

List<int> cell(int row, int column) => [...le(row, 2), ...le(column, 2), 0, 0];

Uint8List number(int row, int column, double value) =>
    record(0x0203, [...cell(row, column), ...float64(value)]);

Uint8List rk(int row, int column, int rk) =>
    record(0x027E, [...cell(row, column), ...le(rk, 4)]);

Uint8List mulRk(int row, int first, List<int> rks) => record(0x00BD, [
  ...le(row, 2),
  ...le(first, 2),
  for (final value in rks) ...[0, 0, ...le(value, 4)],
  ...le(first + rks.length - 1, 2),
]);

Uint8List labelSst(int row, int column, int index) =>
    record(0x00FD, [...cell(row, column), ...le(index, 4)]);

Uint8List label(int row, int column, String text) =>
    record(0x0204, [...cell(row, column), ...unicodeString(text)]);

Uint8List boolErr(int row, int column, int value, {bool error = false}) =>
    record(0x0205, [...cell(row, column), value, error ? 1 : 0]);

Uint8List blank(int row, int column) => record(0x0201, cell(row, column));

/// A MULBLANK record: [count] blank cells of [row] from column [first].
Uint8List mulBlank(int row, int first, int count) => record(0x00BE, [
  ...le(row, 2),
  ...le(first, 2),
  for (var i = 0; i < count; i++) ...le(0, 2),
  ...le(first + count - 1, 2),
]);

/// A ROW record of [row], with no cells of its own.
Uint8List rowRecord(int row) =>
    record(0x0208, [...le(row, 2), ...List.filled(14, 0)]);

/// A FORMULA record whose saved result is [result]: eight bytes, a
/// double or a special value (see [specialResult]). Its formula is `1`.
Uint8List formula(int row, int column, List<int> result) => record(0x0006, [
  ...cell(row, column),
  ...result,
  0, 0, 0, 0, 0, 0, // options, chn
  ...le(3, 2), 0x1E, 1, 0, // ptgInt 1: three bytes
]);

/// The special result of a formula: 0 text (a STRING record follows), 1 a
/// boolean, 2 an error, 3 empty text; [value] for 1 and 2.
List<int> specialResult(int kind, [int value = 0]) => [
  kind,
  0,
  value,
  0,
  0,
  0,
  0xFF,
  0xFF,
];

Uint8List stringRecord(String text) => record(0x0207, unicodeString(text));

/// A shared formula record, which may come between a FORMULA and its
/// STRING.
Uint8List shrFmla(int row, int column) =>
    record(0x04BC, [...le(row, 2), ...le(row, 2), column, column, 0, 1, 0, 0]);

/// A BOUNDSHEET record of [name] for a sheet whose BOF is at [position];
/// [kind] 0 a worksheet, 1 a macro sheet, 2 a chart; [hidden] 1.
Uint8List boundSheet(
  int position,
  String name, {
  int kind = 0,
  int hidden = 0,
}) {
  final wide = name.codeUnits.any((c) => c > 0xFF);
  return record(0x0085, [
    ...le(position, 4),
    hidden,
    kind,
    name.length,
    wide ? 1 : 0,
    ...chars(name, wide: wide),
  ]);
}

/// The data of an SST record (and of its CONTINUE records when it is
/// split by [splits]): [total] and the unique strings. Each of [strings]
/// is its bytes as [sstString] gives them.
List<int> sstData(List<List<int>> strings, {int? total}) => [
  ...le(total ?? strings.length, 4),
  ...le(strings.length, 4),
  for (final s in strings) ...s,
];

/// An XLUnicodeRichExtendedString without its runs or extension unless
/// asked: [runs] formatting runs and [extension] bytes of phonetic data
/// after the characters.
List<int> sstString(
  String text, {
  bool? wide,
  int runs = 0,
  int extension = 0,
}) {
  final twoBytes = wide ?? text.codeUnits.any((c) => c > 0xFF);
  return [
    ...le(text.length, 2),
    (twoBytes ? 1 : 0) | (runs > 0 ? 8 : 0) | (extension > 0 ? 4 : 0),
    if (runs > 0) ...le(runs, 2),
    if (extension > 0) ...le(extension, 4),
    ...chars(text, wide: twoBytes),
    ...List.filled(runs * 4, 0xAB),
    ...List.filled(extension, 0xCD),
  ];
}

/// An SST record whose data is split into an SST record and CONTINUE
/// records at the offsets [at] (into the data); [options] the byte of
/// options to put at the start of each CONTINUE (null for none, where a
/// split falls between strings).
List<int> splitRecords(
  int type,
  List<int> data,
  List<(int at, int? options)> splits,
) {
  final starts = [0, for (final (at, _) in splits) at];
  final ends = [for (final (at, _) in splits) at, data.length];
  return [
    for (var i = 0; i < starts.length; i++)
      ...record(i == 0 ? type : 0x003C, [
        if (i > 0 && splits[i - 1].$2 != null) splits[i - 1].$2!,
        ...data.sublist(starts[i], ends[i]),
      ]),
  ];
}

/// The Workbook stream of a BIFF8 workbook: the globals ([globals] after
/// the BOF, before the sheets' BOUNDSHEET records, and [sst] after them),
/// then each sheet of [sheets]: its name, its kind and its records
/// between BOF and EOF.
Uint8List workbookStream(
  List<(String name, int kind, List<Uint8List> records)> sheets, {
  List<Uint8List> globals = const [],
  List<int> sst = const [],
  int version = 0x0600,
  List<int> hidden = const [],
}) {
  Uint8List globalsWith(List<int> positions) {
    final out = BytesBuilder()..add(bofRecord(5, version: version));
    globals.forEach(out.add);
    for (var i = 0; i < sheets.length; i++) {
      out.add(
        boundSheet(
          positions[i],
          sheets[i].$1,
          kind: sheets[i].$2,
          hidden: hidden.contains(i) ? 1 : 0,
        ),
      );
    }
    out
      ..add(sst)
      ..add(eofRecord());
    return out.takeBytes();
  }

  final bodies = [
    for (final (_, kind, records) in sheets)
      (BytesBuilder()
            ..add(bofRecord(kind == 2 ? 0x20 : 0x10, version: version))
            ..add(records.expand((r) => r).toList())
            ..add(eofRecord()))
          .takeBytes(),
  ];
  // The globals' length does not depend on the positions: compute it once.
  final length = globalsWith(List.filled(sheets.length, 0)).length;
  final positions = <int>[];
  var at = length;
  for (final body in bodies) {
    positions.add(at);
    at += body.length;
  }
  return (BytesBuilder()
        ..add(globalsWith(positions))
        ..add(bodies.expand((b) => b).toList()))
      .takeBytes();
}

/// An OLE2 compound file holding [streams] at its root: version 3 with
/// 512-byte sectors, or version 4 with 4096-byte ones when [shift] is 12.
/// Streams under 4096 bytes go in the mini stream, as the format wants.
Uint8List compoundFile(Map<String, List<int>> streams, {int shift = 9}) {
  final sectorSize = 1 << shift;
  final perSector = sectorSize ~/ 4;
  const free = 0xFFFFFFFF;
  const end = 0xFFFFFFFE;
  const fatMark = 0xFFFFFFFD;
  int sectorsOf(int bytes) => (bytes + sectorSize - 1) ~/ sectorSize;

  final names = streams.keys.toList();
  final small = [
    for (final n in names)
      if (streams[n]!.length < 4096) n,
  ];
  final large = [
    for (final n in names)
      if (streams[n]!.length >= 4096) n,
  ];
  // The mini stream: each small stream in 64-byte mini sectors.
  final mini = BytesBuilder();
  final miniStart = <String, int>{};
  final miniLinks = <int>[];
  for (final n in small) {
    final data = streams[n]!;
    final count = (data.length + 63) ~/ 64;
    miniStart[n] = data.isEmpty ? end : mini.length ~/ 64;
    for (var i = 0; i < count; i++) {
      miniLinks.add(i == count - 1 ? end : mini.length ~/ 64 + i + 1);
    }
    mini
      ..add(data)
      ..add(List.filled(count * 64 - data.length, 0));
  }
  final miniBytes = mini.takeBytes();
  final miniFat = [for (final link in miniLinks) ...le(link, 4)];
  final directorySectors = sectorsOf((names.length + 1) * 128);
  final miniFatSectors = sectorsOf(miniFat.length);
  final miniSectors = sectorsOf(miniBytes.length);
  final largeSectors = [for (final n in large) sectorsOf(streams[n]!.length)];
  final body =
      directorySectors +
      miniFatSectors +
      miniSectors +
      largeSectors.fold<int>(0, (a, b) => a + b);
  var fatSectors = 1;
  while (fatSectors * perSector < fatSectors + body) {
    fatSectors++;
  }
  final total = fatSectors + body;
  final fat = List<int>.filled(fatSectors * perSector, free);
  var next = 0;
  int chain(int count) {
    if (count == 0) {
      return end;
    }
    final start = next;
    for (var i = 0; i < count; i++) {
      fat[next] = i == count - 1 ? end : next + 1;
      next++;
    }
    return start;
  }

  for (var i = 0; i < fatSectors; i++) {
    fat[next++] = fatMark;
  }
  final directoryStart = chain(directorySectors);
  final miniFatStart = chain(miniFatSectors);
  final miniStreamStart = chain(miniSectors);
  final largeStart = <String, int>{
    for (var i = 0; i < large.length; i++) large[i]: chain(largeSectors[i]),
  };

  final file = Uint8List(sectorSize * (total + 1));
  final data = ByteData.sublistView(file);
  file.setRange(0, 8, const [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]);
  data
    ..setUint16(24, 0x003E, Endian.little)
    ..setUint16(26, shift == 12 ? 4 : 3, Endian.little)
    ..setUint16(28, 0xFFFE, Endian.little)
    ..setUint16(30, shift, Endian.little)
    ..setUint16(32, 6, Endian.little)
    ..setUint32(40, shift == 12 ? directorySectors : 0, Endian.little)
    ..setUint32(44, fatSectors, Endian.little)
    ..setUint32(48, directoryStart, Endian.little)
    ..setUint32(56, 4096, Endian.little)
    ..setUint32(60, miniFatSectors == 0 ? end : miniFatStart, Endian.little)
    ..setUint32(64, miniFatSectors, Endian.little)
    ..setUint32(68, end, Endian.little)
    ..setUint32(72, 0, Endian.little);
  for (var i = 0; i < 109; i++) {
    data.setUint32(76 + i * 4, i < fatSectors ? i : free, Endian.little);
  }
  int offset(int sector) => (sector + 1) * sectorSize;
  for (var i = 0; i < fat.length; i++) {
    data.setUint32(
      offset(i ~/ perSector) + (i % perSector) * 4,
      fat[i],
      Endian.little,
    );
  }
  // The directory: the root, then each stream, chained as right siblings.
  void entry(
    int index,
    String name,
    int type,
    int start,
    int size, {
    int child = free,
    int right = free,
  }) {
    final at = offset(directoryStart) + index * 128;
    for (var c = 0; c < name.length; c++) {
      data.setUint16(at + c * 2, name.codeUnitAt(c), Endian.little);
    }
    data
      ..setUint16(at + 64, (name.length + 1) * 2, Endian.little)
      ..setUint8(at + 66, type)
      ..setUint8(at + 67, 1) // black
      ..setUint32(at + 68, free, Endian.little)
      ..setUint32(at + 72, right, Endian.little)
      ..setUint32(at + 76, child, Endian.little)
      ..setUint32(at + 116, start, Endian.little)
      ..setUint32(at + 120, size, Endian.little);
  }

  entry(
    0,
    'Root Entry',
    5,
    miniBytes.isEmpty ? end : miniStreamStart,
    miniBytes.length,
    child: names.isEmpty ? free : 1,
  );
  for (var i = 0; i < names.length; i++) {
    final n = names[i];
    final bytes = streams[n]!;
    entry(
      i + 1,
      n,
      2,
      bytes.length < 4096 ? miniStart[n]! : largeStart[n]!,
      bytes.length,
      right: i + 1 < names.length ? i + 2 : free,
    );
  }
  if (miniFat.isNotEmpty) {
    file.setRange(
      offset(miniFatStart),
      offset(miniFatStart) + miniFat.length,
      miniFat,
    );
    // The rest of the mini FAT's last sector: free.
    for (
      var at = offset(miniFatStart) + miniFat.length;
      at < offset(miniFatStart) + miniFatSectors * sectorSize;
      at += 4
    ) {
      data.setUint32(at, free, Endian.little);
    }
  }
  if (miniBytes.isNotEmpty) {
    file.setRange(
      offset(miniStreamStart),
      offset(miniStreamStart) + miniBytes.length,
      miniBytes,
    );
  }
  for (final n in large) {
    final bytes = streams[n]!;
    file.setRange(
      offset(largeStart[n]!),
      offset(largeStart[n]!) + bytes.length,
      bytes,
    );
  }
  return file;
}

/// A whole `.xls` file: [workbookStream] in a compound file.
Uint8List xlsFile(
  List<(String name, int kind, List<Uint8List> records)> sheets, {
  List<Uint8List> globals = const [],
  List<int> sst = const [],
  int version = 0x0600,
  List<int> hidden = const [],
  int shift = 9,
  int padTo = 0,
}) {
  var stream = workbookStream(
    sheets,
    globals: globals,
    sst: sst,
    version: version,
    hidden: hidden,
  );
  if (stream.length < padTo) {
    stream = Uint8List.fromList([
      ...stream,
      ...List.filled(padTo - stream.length, 0),
    ]);
  }
  return compoundFile({'Workbook': stream}, shift: shift);
}
