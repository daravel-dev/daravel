import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_excel/daravel_excel.dart';
import 'package:test/test.dart';

import 'support/xls_builder.dart';
import 'support/xls_samples.dart';

/// A workbook xlwt wrote (test/fixtures/xlwt_workbook.py, with xlwt
/// 1.3): Students, "Many strings" (1000 rows and two strings of
/// 10,000 characters, split across CONTINUE records) and Empty.
final Uint8List _xlwt = File('test/fixtures/xlwt_workbook.xls')
    .readAsBytesSync();

const String _biff5 = '.xls (Excel 5.0/95, BIFF5)';
const String _password = 'a password-protected workbook';

Future<XlsReader> _open(List<int> bytes) =>
    XlsReader.open(RandomAccessSource.bytes(bytes));

/// Every row of every sheet of [bytes], by sheet name.
Future<Map<String, List<(int, List<Object?>)>>> _read(List<int> bytes) async {
  final reader = await _open(bytes);
  try {
    return {
      for (final sheet in reader.sheets)
        sheet.name: [
          await for (final row in reader.rows(sheet)) (row.number, row.cells),
        ],
    };
  } finally {
    await reader.close();
  }
}

/// [rows] as lists, which `equals` compares deeply (a record's list
/// field is compared by identity).
List<List<Object?>> _plain(Iterable<(int, List<Object?>)> rows) => [
  for (final (number, cells) in rows) [number, cells],
];

TypeMatcher<UnsupportedSpreadsheetFormatException> _unsupported(
  String format,
) => isA<UnsupportedSpreadsheetFormatException>().having(
  (e) => e.format,
  'format',
  format,
);

final class _Rows implements FromCollection {
  @override
  List<Object?> collection() => [
    ['a', 1],
  ];
}

/// `XlsReader` (#719): legacy Excel 97-2003 workbooks, BIFF8 in an OLE2
/// compound file.
void main() {
  group('a workbook Excel-compatible software wrote', () {
    test('its worksheets, their rows and values as an .xlsx gives '
        'them', () async {
      final sheets = await _read(_xlwt);
      expect(sheets.keys, ['Students', 'Many strings', 'Empty']);
      expect(_plain(sheets['Students']!), [
        [
          1,
          ['Name', 'Score', 'Passed', 'Born', 'Note'],
        ],
        // A date is its serial number, as in an .xlsx: 2001-05-17.
        [
          2,
          ['Ani', 91, true, 37028, 'ok'],
        ],
        [
          3,
          ['Budi', 72.5, false, 36525],
        ],
        [
          4,
          ['Siti Ñúñez 漢字 😀', -3, null, null, 'line\nbreak'],
        ],
        // Row 5 holds nothing and is not listed.
        [
          6,
          [null, null, null, 'only D'],
        ],
        [
          8,
          [
            0,
            1,
            -1,
            536870911,
            -536870912,
            536870912,
            1234567890123,
            0.01,
            12.34,
            1e-10,
            -2.5,
            3,
          ],
        ],
        // A formula saved without a result: an empty string.
        [
          9,
          [''],
        ],
      ]);
      expect(sheets['Empty'], isEmpty);
      // `==` holds between 3 and 3.0: the types, apart. A whole number is
      // an int, as from an .xlsx, the RK ones and the others alike.
      final students = sheets['Students']!;
      final numbers = students.firstWhere((row) => row.$1 == 8).$2;
      expect(
        [for (final n in numbers) n.runtimeType],
        [...List.filled(7, int), ...List.filled(4, double), int],
      );
      expect(students[1].$2[1], isA<int>());
      expect(students[2].$2[1], isA<double>());
    });

    test('shared strings past one record: a thousand, and two of 10,000 '
        'characters', () async {
      final rows = (await _read(_xlwt))['Many strings']!;
      expect(rows, hasLength(1000));
      expect(rows.first.$2.first, 'string number 0 é');
      expect(_plain([rows.last]), [
        [
          1000,
          ['string number 999 é'],
        ],
      ]);
      expect(rows[0].$2[1], 'x' * 10000);
      expect(rows[1].$2[1], 'ü' * 5000 + '漢' * 5000);
    });
  });

  group('every kind of record', () {
    // The sample's Workbook stream is under 4096 bytes: in the mini
    // stream. Padded, it takes sectors of its own; shift 12 makes a
    // version 4 file, with 4096-byte sectors.
    for (final (name, bytes) in [
      ('in the mini stream', () => sample()),
      ('in 512-byte sectors', () => sample(padTo: 5000)),
      ('in a version 4 file', () => sample(shift: 12)),
      ('in 4096-byte sectors', () => sample(shift: 12, padTo: 9000)),
    ]) {
      test(name, () async {
        final sheets = await _read(bytes());
        // The chart sheet and the macro sheet are left out; the hidden
        // worksheet is read.
        expect(sheets.keys, ['Data', 'Hidden']);
        expect(_plain(sheets['Data']!), _plain(sampleRows));
        expect(
          [for (final cell in sheets['Data']![1].$2) cell.runtimeType],
          [String, double, int, double, double, int],
        );
        expect(_plain(sheets['Hidden']!), [
          [
            1,
            ['hidden but read'],
          ],
        ]);
      });
    }

    test('a LABEL whose characters go on in a CONTINUE record, in two '
        'bytes each there', () async {
      // Row 0, column 0, format 0; 8 characters, 4 in one byte each.
      final data = [
        ...le(0, 2),
        ...le(0, 2),
        ...le(0, 2),
        ...le(8, 2),
        0,
        ...latin1.encode('abcd'),
        ...chars('éfgh', wide: true),
      ];
      final file = xlsFile([
        (
          'S',
          0,
          [
            Uint8List.fromList(splitRecords(0x0204, data, [(13, 1)])),
            label(1, 0, 'after'),
          ],
        ),
      ]);
      expect(_plain((await _read(file))['S']!), [
        [
          1,
          ['abcdéfgh'],
        ],
        [
          2,
          ['after'],
        ],
      ]);
    });

    test('a sheet that is not the reader\'s is refused', () async {
      final reader = await _open(sample());
      addTearDown(reader.close);
      final other = (await _open(sample())).sheets.first;
      expect(() => reader.rows(other).toList(), throwsArgumentError);
    });
  });

  group('what it does not read', () {
    test('a password-protected workbook', () async {
      final file = xlsFile(
        [
          ('Data', 0, [label(0, 0, 'secret')]),
        ],
        globals: [
          record(0x002F, [0, 0, ...List.filled(52, 0)]),
        ],
      );
      await expectLater(_open(file), throwsA(_unsupported(_password)));
    });

    test('a workbook of Excel 5.0/95', () async {
      final biff5 = xlsFile([
        ('Data', 0, [label(0, 0, 'old')]),
      ], version: 0x0500);
      await expectLater(_open(biff5), throwsA(_unsupported(_biff5)));
      // As Excel 5.0 stores it: a Book stream, no Workbook.
      final book = compoundFile({'Book': workbookStream(const [])});
      await expectLater(_open(book), throwsA(_unsupported(_biff5)));
    });
  });

  group('a damaged file is an XlsFormatException', () {
    final damaged = <String, List<int> Function()>{
      'not a compound file': () => utf8.encode('not an xls at all'),
      'a compound file cut short': () => sample(padTo: 5000).sublist(0, 2048),
      'without a Workbook stream': () =>
          compoundFile({'WordDocument': List.filled(64, 1)}),
      'a Workbook stream without a BOF': () => compoundFile({
        'Workbook': [...eofRecord()],
      }),
      'globals without an EOF': () => compoundFile({'Workbook': bofRecord(5)}),
      'a record past the end of the stream': () => compoundFile({
        'Workbook': [...bofRecord(5), 0x85, 0, 0xFF, 0x7F, 1, 2],
      }),
    };
    damaged.forEach((name, bytes) {
      test(name, () async {
        await expectLater(_open(bytes()), throwsA(isA<XlsFormatException>()));
      });
    });

    test('a sheet whose records are not where the workbook says, or that '
        'refer to a string the workbook lacks', () async {
      Future<void> rowsOf(List<int> stream) async {
        final reader = await _open(compoundFile({'Workbook': stream}));
        try {
          await reader.rows(reader.sheets.single).toList();
        } finally {
          await reader.close();
        }
      }

      final missing = [
        ...bofRecord(5),
        ...boundSheet(100000, 'Gone'),
        ...eofRecord(),
      ];
      await expectLater(rowsOf(missing), throwsA(isA<XlsFormatException>()));
      final noString = workbookStream([
        ('Data', 0, [labelSst(0, 0, 3)]),
      ]);
      await expectLater(rowsOf(noString), throwsA(isA<XlsFormatException>()));
      final noEnd = workbookStream([
        ('Data', 0, [label(0, 0, 'x')]),
      ]);
      // Without the sheet's EOF.
      await expectLater(
        rowsOf(noEnd.sublist(0, noEnd.length - 4)),
        throwsA(isA<XlsFormatException>()),
      );
    });
  });

  group('through Excel', () {
    test('toArray reads it whatever the name or type says', () async {
      for (final source in <Object>[
        _xlwt,
        UploadedFile.fromBytes(_xlwt, name: 'students.xlsx'),
        UploadedFile.fromBytes(_xlwt, name: 'students.xls'),
      ]) {
        final [students, many, empty] = await Excel.toArray(
          source,
          headingRow: true,
          type: source is List<int> ? ExcelType.xlsx : null,
        );
        expect(students.first, {
          'name': 'Ani',
          'score': 91,
          'passed': true,
          'born': 37028,
          'note': 'ok',
        });
        expect(many, hasLength(999));
        expect(empty, isEmpty);
      }
    });

    test('a workbook refused once it is read names the file', () async {
      final encrypted = xlsFile(
        [
          ('Data', 0, [label(0, 0, 'secret')]),
        ],
        globals: [
          record(0x002F, [0, 0, ...List.filled(52, 0)]),
        ],
      );
      await expectLater(
        Excel.toArray(UploadedFile.fromBytes(encrypted, name: 'pay.xls')),
        throwsA(
          _unsupported(_password)
              .having((e) => e.fileName, 'fileName', 'pay.xls'),
        ),
      );
    });

    test('ExcelType.xls: by its name, read but not written', () async {
      expect(ExcelType.fromFileName('report.xls'), ExcelType.xls);
      expect(ExcelType.fromFileName('REPORT.XLT'), ExcelType.xls);
      expect(ExcelType.xls.contentType, 'application/vnd.ms-excel');
      await expectLater(
        Excel.raw(_Rows(), ExcelType.xls),
        throwsUnsupportedError,
      );
      expect(
        () => Excel.download(_Rows(), 'report.xls'),
        throwsUnsupportedError,
      );
      expect(
        () => Excel.stream(_Rows(), ExcelType.xls),
        throwsUnsupportedError,
      );
    });
  });
}
