import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/zip.dart' show ZipStreamWriter;
import 'package:test/test.dart';

import 'support/xls_builder.dart';
import 'support/xls_samples.dart';

final Uint8List _xlwt = File('test/fixtures/xlwt_workbook.xls')
    .readAsBytesSync();

/// Every row of every sheet of [bytes], by sheet name.
Future<Map<String, List<List<Object?>>>> _read(List<int> bytes) async {
  final reader = await XlsReader.open(RandomAccessSource.bytes(bytes));
  try {
    return {
      for (final sheet in reader.sheets)
        sheet.name: [
          await for (final row in reader.rows(sheet)) [row.number, row.cells],
        ],
    };
  } finally {
    await reader.close();
  }
}

/// The rows of the one sheet `S` holding [records].
Future<List<List<Object?>>> _sheet(
  List<Uint8List> records, {
  List<int> sst = const [],
}) async => (await _read(
  compoundFile({
    'Workbook': workbookStream([('S', 0, records)], sst: sst),
  }),
))['S']!;

final Matcher _format = throwsA(isA<XlsFormatException>());

/// Where the directory entry of [name] starts in [file].
int _entryOf(Uint8List file, String name) {
  final units = [for (final c in name.codeUnits) ...le(c, 2)];
  outer:
  for (var at = 0; at + units.length <= file.length; at += 128) {
    for (var i = 0; i < units.length; i++) {
      if (file[at + i] != units[i]) {
        continue outer;
      }
    }
    return at;
  }
  throw StateError('No entry $name');
}

/// An .xlsx holding only its workbook part, [workbook].
Uint8List _xlsx(String workbook) {
  final zip = ZipStreamWriter.buffered();
  zip.entry('xl/workbook.xml')
    ..addString(workbook)
    ..close();
  zip.finish();
  return Uint8List.fromList([for (final c in zip.take()) ...c]);
}

/// Hostile and damaged `.xls` files (#719, round 2): each is an
/// [XlsFormatException], never a RangeError nor a row of millions of
/// cells.
void main() {
  group('cells past column IV, the last BIFF8 holds', () {
    final records = <String, Uint8List>{
      'LABEL': label(0, 256, 'x'),
      'NUMBER': number(0, 65535, 1),
      'RK': rk(0, 300, 2 << 2 | 2),
      'BOOLERR': boolErr(0, 256, 1),
      'FORMULA': formula(0, 256, float64(1)),
      'MULRK': mulRk(0, 254, [6, 6, 6]),
    };
    records.forEach((name, record) {
      test(name, () async {
        await expectLater(_sheet([record]), _format);
      });
    });

    test('a LABELSST', () async {
      final sst = record(0x00FC, sstData([sstString('a')]));
      await expectLater(_sheet([labelSst(0, 256, 0)], sst: sst), _format);
      expect(await _sheet([labelSst(0, 255, 0)], sst: sst), [
        [
          1,
          [...List.filled(255, null), 'a'],
        ],
      ]);
    });

    test('column IV itself is read', () async {
      expect(await _sheet([label(0, 255, 'x')]), [
        [
          1,
          [...List.filled(255, null), 'x'],
        ],
      ]);
    });
  });

  group('a MULRK', () {
    List<int> head(int first) => [...le(0, 2), ...le(first, 2)];
    List<int> rkCell(int value) => [0, 0, ...le(value, 4)];

    test('whose last column is not its first plus its count', () async {
      final wrong = record(0x00BD, [
        ...head(0),
        ...rkCell(6),
        ...rkCell(6),
        ...le(5, 2),
      ]);
      await expectLater(_sheet([wrong]), _format);
    });

    test('whose length is not a whole number of cells', () async {
      final ragged = record(0x00BD, [
        ...head(0),
        ...rkCell(6),
        0,
        0,
        0,
        // The last column one cell gives: only the length is wrong.
        ...le(0, 2),
      ]);
      await expectLater(_sheet([ragged]), _format);
    });

    test('without a cell', () async {
      await expectLater(
        _sheet([
          record(0x00BD, [...head(3), ...le(2, 2)]),
        ]),
        _format,
      );
    });

    test('that is right is read', () async {
      expect(
        await _sheet([
          mulRk(0, 1, [6 << 2 | 2, 7 << 2 | 2]),
        ]),
        [
          [
            1,
            [null, 6, 7],
          ],
        ],
      );
    });
  });

  test('a ROW record too short for its row number', () async {
    await expectLater(
      _sheet([
        record(0x0208, [1]),
      ]),
      _format,
    );
  });

  test('a string whose characters go on in an empty CONTINUE', () async {
    final head = record(0x0204, [
      ...cell(0, 0),
      ...le(8, 2),
      0,
      ...'abcd'.codeUnits,
    ]);
    await expectLater(_sheet([head, record(0x003C, const [])]), _format);
    await expectLater(
      _sheet([
        head,
        record(0x003C, const []),
        record(0x003C, [0, ...'efgh'.codeUnits]),
      ]),
      _format,
    );
  });

  test('an SST that holds fewer strings than it says', () async {
    final sst = record(0x00FC, [
      ...le(3, 4),
      ...le(3, 4),
      ...sstString('a'),
      ...sstString('b'),
    ]);
    await expectLater(_sheet([labelSst(0, 0, 0)], sst: sst), _format);
  });

  group('an SST of many strings', () {
    /// A workbook whose SST lists [count] strings of no characters, three
    /// bytes each, in records of 8,224 bytes of data, as Excel splits it.
    Uint8List workbook(int count) {
      final data = Uint8List(8 + count * 3);
      ByteData.sublistView(data)
        ..setUint32(0, count, Endian.little)
        ..setUint32(4, count, Endian.little);
      final sst = BytesBuilder(copy: false);
      for (var at = 0; at < data.length; at += 8224) {
        final end = at + 8224 < data.length ? at + 8224 : data.length;
        sst.add(record(at == 0 ? 0x00FC : 0x003C, data.sublist(at, end)));
      }
      return compoundFile({
        'Workbook': workbookStream([
          ('S', 0, [labelSst(0, 0, count - 1)]),
        ], sst: sst.takeBytes()),
      }, shift: 12);
    }

    test('is read up to XlsReader.maxSharedStrings', () async {
      final rows = (await _read(workbook(XlsReader.maxSharedStrings)))['S']!;
      expect(rows, [
        [
          1,
          [''],
        ],
      ]);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('is refused past it, before a string is read', () async {
      final watch = Stopwatch()..start();
      await expectLater(
        _read(workbook(XlsReader.maxSharedStrings + 1)),
        throwsA(
          isA<XlsFormatException>().having(
            (e) => e.message,
            'message',
            'The SST record lists ${XlsReader.maxSharedStrings + 1} '
                'strings, more than ${XlsReader.maxSharedStrings}.',
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    }, timeout: const Timeout(Duration(minutes: 1)));
  });

  group('the compound file', () {
    test('cut anywhere: a FAT that lists sectors past the end', () async {
      for (final whole in [sample(padTo: 5000), _xlwt]) {
        for (var length = 512; length < whole.length; length += 97) {
          await expectLater(
            _read(whole.sublist(0, length)),
            _format,
            reason: 'cut at $length of ${whole.length}',
          );
        }
      }
    });

    test('a chain that goes to a sector the FAT has room for but the file '
        'does not hold', () async {
      final file = sample(padTo: 5000);
      final at = _entryOf(file, 'Workbook');
      // 13 sectors in the file, 128 in the one FAT sector.
      expect(file.length, lessThan(100 * 512));
      ByteData.sublistView(file).setUint32(at + 116, 100, Endian.little);
      await expectLater(_read(file), _format);
    });

    test('a version 4 stream whose size needs more than 32 bits', () async {
      final file = sample(shift: 12, padTo: 9000);
      final at = _entryOf(file, 'Workbook');
      ByteData.sublistView(file).setUint32(at + 124, 1, Endian.little);
      await expectLater(_read(file), _format);
      // The whole 64 bits, past what a signed int holds.
      ByteData.sublistView(file).setUint32(at + 124, 0x80000000, Endian.little);
      await expectLater(_read(file), _format);
    });

    test(
      'a version 3 file may leave garbage in the high half of a size',
      () async {
        final file = sample(padTo: 5000);
        final at = _entryOf(file, 'Workbook');
        ByteData.sublistView(file).setUint32(at + 124, 0xDEAD, Endian.little);
        expect((await _read(file)).keys, ['Data', 'Hidden']);
      },
    );
  });

  group('the 1904 date system', () {
    test('an .xls says it uses it with a DATEMODE record', () async {
      Future<bool> date1904(List<Uint8List> globals) async {
        final reader = await XlsReader.open(
          RandomAccessSource.bytes(
            compoundFile({
              'Workbook': workbookStream([
                ('S', 0, [number(0, 0, 0)]),
              ], globals: globals),
            }),
          ),
        );
        addTearDown(reader.close);
        return reader.date1904;
      }

      expect(await date1904(const []), isFalse);
      expect(await date1904([record(0x0022, le(0, 2))]), isFalse);
      expect(await date1904([record(0x0022, le(1, 2))]), isTrue);
      await expectLater(date1904([record(0x0022, const [])]), _format);
    });

    test('an .xlsx with workbookPr', () async {
      Future<bool> date1904(String pr) async {
        final reader = await XlsxReader.open(
          RandomAccessSource.bytes(
            _xlsx('<workbook xmlns="x">$pr<sheets/></workbook>'),
          ),
        );
        addTearDown(reader.close);
        return reader.date1904;
      }

      expect(await date1904(''), isFalse);
      expect(await date1904('<workbookPr date1904="0"/>'), isFalse);
      expect(await date1904('<workbookPr date1904="false"/>'), isFalse);
      expect(await date1904('<workbookPr/>'), isFalse);
      expect(await date1904('<workbookPr date1904="1"/>'), isTrue);
      expect(await date1904('<workbookPr date1904="true"/>'), isTrue);
      // What else PhpSpreadsheet takes, and what it does not.
      for (final (value, taken) in [
        ('TRUE', true),
        ('2', true),
        ('-1', true),
        ('0.0', true),
        ('True', false),
        ('FALSE', false),
        ('yes', false),
        ('NaN', false),
        ('', false),
      ]) {
        expect(
          await date1904('<workbookPr date1904="$value"/>'),
          taken,
          reason: value,
        );
      }
    });

    test('ExcelDate converts its serials', () {
      expect(ExcelDate.toDateTime(0, date1904: true), DateTime.utc(1904));
      expect(
        ExcelDate.toDateTime(45000.5, date1904: true),
        ExcelDate.toDateTime(46462.5),
      );
      expect(
        ExcelDate.fromDateTime(DateTime.utc(2024, 3, 1), date1904: true),
        ExcelDate.fromDateTime(DateTime.utc(2024, 3, 1)) - 1462,
      );
      expect(ExcelDate.fromDateTime(DateTime.utc(1904), date1904: true), 0);
    });
  });

  test(
    'random cuts and flipped bytes are a format error or read',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final random = Random(719);
      for (final (name, original) in [
        ('xlwt', _xlwt),
        ('sample', sample()),
        ('padded sample', sample(padTo: 5000)),
      ]) {
        for (var round = 0; round < 300; round++) {
          var bytes = Uint8List.fromList(original);
          if (random.nextInt(3) == 0) {
            bytes = bytes.sublist(0, random.nextInt(bytes.length));
          }
          for (var flips = random.nextInt(8); flips > 0; flips--) {
            if (bytes.isEmpty) {
              break;
            }
            bytes[random.nextInt(bytes.length)] = random.nextInt(256);
          }
          try {
            await _read(bytes);
          } on XlsFormatException {
            // Expected.
          } on UnsupportedSpreadsheetFormatException {
            // Expected: a flipped version or a FILEPASS.
          } on Object catch (error) {
            fail('$name, round $round: ${error.runtimeType}: $error');
          }
        }
      }
    },
  );

  _round3();
}

int _u32(Uint8List bytes, int at) =>
    ByteData.sublistView(bytes).getUint32(at, Endian.little);

void _setU32(Uint8List bytes, int at, int value) =>
    ByteData.sublistView(bytes).setUint32(at, value, Endian.little);

/// A Workbook stream whose globals list one BOUNDSHEET per offset that
/// [offsets] gives (from where the bodies start), then [bodies] sheets
/// of one cell each.
Uint8List _sheetsAt(
  List<int> Function(int bodiesAt, int body) offsets, {
  required int count,
  int bodies = 1,
}) {
  final body = [...bofRecord(0x10), ...number(0, 0, 1), ...eofRecord()];
  // Names of one width, so the globals' length does not depend on them.
  final globalsLength =
      bofRecord(5).length +
      count * boundSheet(0, 'S0000').length +
      eofRecord().length;
  final at = offsets(globalsLength, body.length);
  return Uint8List.fromList([
    ...bofRecord(5),
    for (var i = 0; i < count; i++)
      ...boundSheet(at[i], 'S${i.toString().padLeft(4, '0')}'),
    ...eofRecord(),
    for (var i = 0; i < bodies; i++) ...body,
  ]);
}

/// A version 4 compound file (4096-byte sectors) whose directory holds the
/// root and [storages] storages, each the left child of the one before:
/// a tree as deep as it is long. The deepest is an empty `Book` stream,
/// so a walk that reached it says Excel 5.0/95.
Uint8List _deepDirectory(int storages) {
  const size = 4096;
  const perSector = size ~/ 4;
  final entries = storages + 1;
  final dirSectors = (entries * 128 + size - 1) ~/ size;
  var fatSectors = 1;
  while (fatSectors * perSector < fatSectors + dirSectors) {
    fatSectors++;
  }
  final file = Uint8List(size * (1 + fatSectors + dirSectors));
  file.setAll(0, const [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]);
  final data = ByteData.sublistView(file)
    ..setUint16(24, 0x3E, Endian.little)
    ..setUint16(26, 4, Endian.little)
    ..setUint16(28, 0xFFFE, Endian.little)
    ..setUint16(30, 12, Endian.little)
    ..setUint16(32, 6, Endian.little)
    ..setUint32(44, fatSectors, Endian.little)
    ..setUint32(48, fatSectors, Endian.little)
    ..setUint32(56, 4096, Endian.little)
    ..setUint32(60, 0xFFFFFFFE, Endian.little)
    ..setUint32(68, 0xFFFFFFFE, Endian.little);
  for (var i = 0; i < 109; i++) {
    data.setUint32(76 + i * 4, i < fatSectors ? i : 0xFFFFFFFF, Endian.little);
  }
  for (var i = 0; i < fatSectors * perSector; i++) {
    final int link;
    if (i < fatSectors) {
      link = 0xFFFFFFFD;
    } else if (i < fatSectors + dirSectors) {
      link = i == fatSectors + dirSectors - 1 ? 0xFFFFFFFE : i + 1;
    } else {
      link = 0xFFFFFFFF;
    }
    data.setUint32(size + i * 4, link, Endian.little);
  }
  final dir = size * (1 + fatSectors);
  for (var i = 0; i < entries; i++) {
    final at = dir + i * 128;
    final name = switch (i) {
      0 => 'Root Entry',
      _ when i == storages => 'Book',
      _ => 'S$i',
    };
    for (var c = 0; c < name.length; c++) {
      data.setUint16(at + c * 2, name.codeUnitAt(c), Endian.little);
    }
    data
      ..setUint16(at + 64, (name.length + 1) * 2, Endian.little)
      ..setUint8(at + 66, i == 0 ? 5 : (i == storages ? 2 : 1))
      ..setUint32(
        at + 68,
        i > 0 && i < storages ? i + 1 : 0xFFFFFFFF,
        Endian.little,
      )
      ..setUint32(at + 72, 0xFFFFFFFF, Endian.little)
      ..setUint32(at + 76, i == 0 ? 1 : 0xFFFFFFFF, Endian.little)
      ..setUint32(at + 116, 0xFFFFFFFE, Endian.little);
  }
  return file;
}

void _round3() {
  group('the sheets the workbook lists', () {
    // At open: the sheets are checked before any is read.
    Future<Object> openError(Uint8List stream) async {
      try {
        final reader = await XlsReader.open(
          RandomAccessSource.bytes(compoundFile({'Workbook': stream})),
        );
        await reader.close();
      } on Object catch (error) {
        return error;
      }
      return 'read';
    }

    test('many at one offset', () async {
      final stream = _sheetsAt((at, _) => List.filled(2000, at), count: 2000);
      expect(await openError(stream), isA<XlsFormatException>());
      // Two are as wrong as many.
      expect(
        await openError(_sheetsAt((at, _) => [at, at], count: 2)),
        isA<XlsFormatException>(),
      );
    });

    test('listed in another order than they lie in the stream', () async {
      // The second sheet's records come first: each sheet ends where the
      // next one in the stream starts.
      final a = [...bofRecord(0x10), ...label(0, 0, 'a'), ...eofRecord()];
      final b = [...bofRecord(0x10), ...label(0, 0, 'b'), ...eofRecord()];
      final globals =
          bofRecord(5).length +
          2 * boundSheet(0, 'First').length +
          eofRecord().length;
      final stream = Uint8List.fromList([
        ...bofRecord(5),
        ...boundSheet(globals + a.length, 'First'),
        ...boundSheet(globals, 'Secnd'),
        ...eofRecord(),
        ...a,
        ...b,
      ]);
      expect(await _read(compoundFile({'Workbook': stream})), {
        'First': [
          [
            1,
            ['b'],
          ],
        ],
        'Secnd': [
          [
            1,
            ['a'],
          ],
        ],
      });
    });

    test(
      'a sheet that runs into the next one: 1,024 BOFs over junk',
      timeout: const Timeout(Duration(seconds: 30)),
      () async {
        const count = XlsReader.maxSheets;
        final bof = bofRecord(0x10);
        // Records the reader passes over, 2 MB of them.
        final junk = record(0x0099, List.filled(1000, 7));
        for (final eofs in [count, 1]) {
          final stream = _sheetsAt(
            (at, _) => [for (var i = 0; i < count; i++) at + i * bof.length],
            count: count,
            bodies: 0,
          );
          final file = compoundFile({
            'Workbook': [
              ...stream,
              for (var i = 0; i < count; i++) ...bof,
              for (var i = 0; i < 2000; i++) ...junk,
              for (var i = 0; i < eofs; i++) ...eofRecord(),
            ],
          });
          await expectLater(_read(file), _format, reason: '$eofs EOF');
        }
      },
    );

    test('an offset in the globals or at the end of the stream', () async {
      expect(
        await openError(_sheetsAt((_, _) => [0], count: 1)),
        isA<XlsFormatException>(),
      );
      // The globals' EOF record.
      expect(
        await openError(_sheetsAt((at, _) => [at - 4], count: 1)),
        isA<XlsFormatException>(),
      );
      expect(
        await openError(_sheetsAt((at, body) => [at + body], count: 1)),
        isA<XlsFormatException>(),
      );
    });

    test('more than ${XlsReader.maxSheets}', () async {
      Uint8List sheets(int count) => _sheetsAt(
        (at, body) => [for (var i = 0; i < count; i++) at + i * body],
        count: count,
        bodies: count,
      );
      expect(
        await openError(sheets(XlsReader.maxSheets + 1)),
        isA<XlsFormatException>(),
      );
      final reader = await XlsReader.open(
        RandomAccessSource.bytes(
          compoundFile({'Workbook': sheets(XlsReader.maxSheets)}),
        ),
      );
      addTearDown(reader.close);
      expect(reader.sheets, hasLength(XlsReader.maxSheets));
    });
  });

  test(
    'a directory as deep as it is long is walked without recursion',
    () async {
      // Deeper than the stack a recursive walk had; the Book stream at the
      // bottom is found.
      await expectLater(
        _read(_deepDirectory(150000)),
        throwsA(isA<UnsupportedSpreadsheetFormatException>()),
      );
    },
  );

  test('the Workbook stream is found past a sibling before it', () async {
    // The builder links the root's children by their right links.
    final file = compoundFile({
      'Other': List.filled(100, 1),
      'Workbook': workbookStream([
        ('S', 0, [label(0, 0, 'x')]),
      ]),
    });
    expect(await _read(file), {
      'S': [
        [
          1,
          ['x'],
        ],
      ],
    });
  });

  group('sector chains', () {
    test('a FAT chain that loops', () async {
      final file = sample(padTo: 5000);
      final start = _u32(file, _entryOf(file, 'Workbook') + 116);
      final fat = (_u32(file, 76) + 1) * 512;
      _setU32(file, fat + (start + 1) * 4, start);
      await expectLater(_read(file), _format);
    });

    test('a mini FAT chain that loops is refused at once', () async {
      // A small stream, in mini sectors: its second goes back to its first.
      final file = compoundFile({
        'Workbook': workbookStream([
          ('S', 0, [label(0, 0, 'x' * 600)]),
        ]),
      });
      final at = _entryOf(file, 'Workbook');
      final start = _u32(file, at + 116);
      final miniFat = (_u32(file, 60) + 1) * 512;
      _setU32(file, miniFat + (start + 1) * 4, start);
      // At open, where the stream is read, not later from its repeats.
      await expectLater(
        XlsReader.open(RandomAccessSource.bytes(file)),
        _format,
      );
    });

    test('a mini stream cutoff other than 4096', () async {
      final file = sample();
      _setU32(file, 56, 8192);
      await expectLater(_read(file), _format);
      _setU32(file, 56, 0);
      await expectLater(_read(file), _format);
    });
  });

  group('the cells a read holds', () {
    // A NUMBER in the last column of a row: 256 cells for 18 bytes, and
    // the row: 257 against the cap.
    List<Uint8List> wide(int rows, [int from = 0]) => [
      for (var row = from; row < from + rows; row++) number(row, 255, 1),
    ];
    final rowsAtCap = XlsReader.maxCells ~/ 257;

    test('past the cap in one sheet', () async {
      await expectLater(_sheet(wide(rowsAtCap + 1)), _format);
    });

    test('up to it, the sheet reads', () async {
      expect(await _sheet(wide(rowsAtCap)), hasLength(rowsAtCap));
    });

    test('across the sheets of one reader', () async {
      final half = rowsAtCap ~/ 2 + 1;
      final file = compoundFile({
        'Workbook': workbookStream([
          ('A', 0, wide(half)),
          ('B', 0, wide(half)),
        ]),
      });
      await expectLater(_read(file), _format);
    });
  });

  group('MS-XLS conformance (#719, Codex round 1)', () {
    test('a dialog sheet (WSBOOL fDialog) is not listed: the worksheet '
        'after it is the first', () async {
      final read = await _read(
        compoundFile({
          'Workbook': workbookStream([
            ('Prompt', 0, [record(0x0081, le(0x0010, 2))]),
            ('Data', 0, [record(0x0081, le(0, 2)), number(0, 0, 42)]),
          ]),
        }),
      );
      expect(read, {
        'Data': [
          [
            1,
            [42],
          ],
        ],
      });
    });

    test('a FORMULA with a text result and no STRING after it', () async {
      await expectLater(
        _sheet([formula(0, 0, specialResult(0)), number(0, 1, 1)]),
        _format,
      );
    });

    test('a ROW record of its row number only', () async {
      await expectLater(_sheet([record(0x0208, le(0, 2))]), _format);
    });

    test('a ROW record whose columns are out of order or past IV', () async {
      List<int> row(int first, int pastLast) => [
        ...le(0, 2),
        ...le(first, 2),
        ...le(pastLast, 2),
        ...List.filled(10, 0),
      ];
      await expectLater(_sheet([record(0x0208, row(5, 3))]), _format);
      await expectLater(_sheet([record(0x0208, row(0, 257))]), _format);
      await expectLater(_sheet([record(0x0208, row(256, 256))]), _format);
      expect(await _sheet([record(0x0208, row(0, 256))]), [
        [1, <Object?>[]],
      ]);
    });

    test('a BLANK or MULBLANK past column IV', () async {
      await expectLater(_sheet([blank(0, 256)]), _format);
      await expectLater(_sheet([mulBlank(0, 255, 2)]), _format);
    });

    test('a MULBLANK of one cell, as xlwt writes for a merged pair, is '
        'read', () async {
      // write_merge(0, 0, 0, 1, 'Header'): the label, then B1 blank.
      expect(await _sheet([label(0, 0, 'Header'), mulBlank(0, 1, 1)]), [
        [
          1,
          ['Header'],
        ],
      ]);
    });

    test('a MULBLANK without a cell, or whose last column is wrong', () async {
      await expectLater(
        _sheet([
          // The last column no cell gives: only the count is wrong.
          record(0x00BE, [...le(0, 2), ...le(3, 2), ...le(2, 2)]),
        ]),
        _format,
      );
      await expectLater(
        _sheet([
          record(0x00BE, [...le(0, 2), ...le(0, 2), 0, 0, 0, 0, ...le(5, 2)]),
        ]),
        _format,
      );
    });

    test('the test builder declares the bytes of its formula tokens', () {
      // Header 4, cell 6, result 8, options 2, chn 4, then cce and the
      // tokens it counts.
      final bytes = formula(0, 0, float64(1));
      expect(bytes[24] | bytes[25] << 8, bytes.length - 26);
    });

    test('a DATEMODE other than 0 or 1', () async {
      await expectLater(
        _read(
          compoundFile({
            'Workbook': workbookStream(
              [
                ('S', 0, [number(0, 0, 1)]),
              ],
              globals: [record(0x0022, le(2, 2))],
            ),
          }),
        ),
        _format,
      );
    });

    test('a MULRK of one cell', () async {
      await expectLater(
        _sheet([
          mulRk(0, 0, [6 << 2 | 2]),
        ]),
        _format,
      );
    });
  });
}
