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

  test('random cuts and flipped bytes are a format error or read', () async {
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
  });
}
