import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/zip.dart' show ZipStreamWriter;
import 'package:test/test.dart';

import 'support/xls_builder.dart';

/// 1 March 2024 and its serial in each system.
final DateTime _day = DateTime.utc(2024, 3);
const int _serial1900 = 45352;
const int _serial1904 = 43890;

/// An .xlsx whose [sheets] have the heading `Tgl` and these serials.
Uint8List _xlsx(List<List<num>> sheets, {bool date1904 = true}) {
  final zip = ZipStreamWriter.buffered();
  void part(String name, String text) => zip.entry(name)
    ..addString(text)
    ..close();
  part(
    'xl/workbook.xml',
    '<workbook xmlns:r="r"><workbookPr${date1904 ? ' date1904="1"' : ''}/>'
        '<sheets>${[for (var i = 1; i <= sheets.length; i++) '<sheet name="S$i" r:id="r$i"/>'].join()}</sheets></workbook>',
  );
  part(
    'xl/_rels/workbook.xml.rels',
    '<Relationships>${[for (var i = 1; i <= sheets.length; i++) '<Relationship Id="r$i" Type="t/worksheet" Target="s$i.xml"/>'].join()}</Relationships>',
  );
  for (final (i, serials) in sheets.indexed) {
    part(
      'xl/s${i + 1}.xml',
      '<worksheet><sheetData>'
          '<row r="1"><c r="A1" t="inlineStr"><is><t>Tgl</t></is></c></row>'
          '${[for (final (n, serial) in serials.indexed) '<row r="${n + 2}"><c r="A${n + 2}"><v>$serial</v></c></row>'].join()}'
          '</sheetData></worksheet>',
    );
  }
  zip.finish();
  return Uint8List.fromList([for (final chunk in zip.take()) ...chunk]);
}

/// The same as an .xls with one sheet.
Uint8List _xls(List<double> serials, {bool date1904 = true}) => xlsFile(
  [
    (
      'S1',
      0,
      [
        label(0, 0, 'Tgl'),
        for (final (n, serial) in serials.indexed) number(n + 1, 0, serial),
      ],
    ),
  ],
  globals: [if (date1904) record(0x0022, le(1, 2))],
);

DateTime _dateOf(Map<String, Object?> row) =>
    ExcelDate.toDateTime(row['tgl']! as num);

final class _Models with WithHeadingRow implements ToModel {
  final List<DateTime> dates = [];

  @override
  Future<Model?> model(Map<String, Object?> row) async {
    await Future<void>.delayed(Duration.zero);
    dates.add(_dateOf(row));
    return null;
  }
}

final class _Each with WithHeadingRow implements OnEachRow {
  final List<DateTime> dates = [];

  @override
  void onRow(ExcelRow row) => dates.add(_dateOf(row.values));
}

/// Runs [handle] with each chunk of rows.
final class _Rows with WithHeadingRow implements ToCollection {
  _Rows(this.handle);
  final FutureOr<void> Function(List<Map<String, Object?>> rows) handle;

  @override
  FutureOr<void> collection(List<Map<String, Object?>> rows) => handle(rows);
}

final class _Chunks extends _Rows implements WithChunkReading {
  _Chunks(super.handle);

  @override
  int get chunkSize => 1;
}

final class _Valid extends _Rows with SkipsFailures implements WithValidation {
  _Valid(super.handle);
  final List<DateTime> checked = [];

  @override
  Map<String, Object> rules() => {
    'tgl': [
      Rules.min(ExcelDate.fromDateTime(_day)),
      Rules.custom((context) {
        checked.add(ExcelDate.toDateTime(context.value! as num));
        return null;
      }),
    ],
  };
}

final class _Sheets implements WithMultipleSheetImports {
  _Sheets(this.imports);
  final Map<Object, Object> imports;

  @override
  Map<Object, Object> sheets() => imports;
}

/// An export of [rows], each mapped with [cells].
final class _Export implements FromCollection, WithMapping {
  _Export(this.rows, this.cells);
  final List<Object?> rows;
  final List<Object?> Function(Object? row) cells;

  @override
  List<Object?> collection() => rows;

  @override
  List<Object?> map(Object? row) => cells(row);
}

Future<void> _import(Object import, List<int> bytes, [ExcelType? type]) =>
    Excel.import(
      import,
      bytes,
      type: type ?? ExcelType.xlsx,
      transaction: false,
    );

/// Notes the date of a serial, and the serial of a date.
final class _DateJob extends Job {
  const _DateJob(this.serial);
  final int serial;
  static final List<DateTime> dates = [];
  static final List<double> serials = [];

  @override
  String get jobName => 'date';

  @override
  Map<String, Object?> toJson() => {'serial': serial};

  @override
  Future<void> handle(JobContext ctx) async {
    dates.add(ExcelDate.toDateTime(serial));
    serials.add(ExcelDate.fromDateTime(_day));
  }
}

/// Runs [body] in an application, with a database.
Future<void> _inApp(Future<void> Function() body) async {
  final dir = Directory.systemTemp.createTempSync('daravel_excel_');
  final app = Application.configure(basePath: dir.path)
      .withEnv({
        'APP_ENV': 'testing',
        'LOG_LEVEL': 'error',
        'DB_DATABASE': '${dir.path}/app.sqlite',
        'QUEUE_CONNECTION': 'sync',
      })
      .withJobs([
        JobDefinition('date', (json) => _DateJob(json['serial']! as int)),
      ])
      .create();
  await app.boot();
  addTearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });
  await app.run(body);
}

/// The first cell of the workbook [bytes], as a date of the 1900 system.
Future<DateTime> _written(List<int> bytes) async {
  final rows = await Excel.toArray(bytes, type: ExcelType.xlsx);
  return ExcelDate.toDateTime(rows.first.first['0']! as num, date1904: false);
}

/// A workbook that counts its days from 1904 (#949): `ExcelDate` reads the
/// serials of the workbook that is imported, as PhpSpreadsheet does with the
/// calendar that its reader sets.
void main() {
  for (final (name, file) in [
    ('.xlsx', _xlsx([List.filled(2, _serial1904)])),
    ('.xls', _xls(List.filled(2, _serial1904.toDouble()))),
  ]) {
    group('an $name of the 1904 system has its dates', () {
      test('in ToModel', () async {
        final import = _Models();
        await _import(import, file);
        expect(import.dates, [_day, _day]);
      });

      test('in OnEachRow', () async {
        final import = _Each();
        await _import(import, file);
        expect(import.dates, [_day, _day]);
      });

      test('in ToCollection, whole and in chunks', () async {
        final dates = <List<DateTime>>[];
        await _import(_Rows((rows) => dates.add([...rows.map(_dateOf)])), file);
        await _import(
          _Chunks((rows) => dates.add([...rows.map(_dateOf)])),
          file,
        );
        expect(dates, [
          [_day, _day],
          [_day],
          [_day],
        ]);
      });

      test('in the rules, which may make a serial of a date', () async {
        final dates = <DateTime>[];
        final import = _Valid((rows) => dates.addAll(rows.map(_dateOf)));
        await _inApp(() => _import(import, file));
        expect(import.failures(), isEmpty);
        expect(import.checked, [_day, _day]);
        expect(dates, [_day, _day]);
      });
    });
  }

  test('each sheet of a workbook of the 1904 system has its dates', () async {
    final first = _Each();
    final second = _Models();
    await _import(
      _Sheets({0: first, 'S2': second}),
      _xlsx([
        [_serial1904],
        [_serial1904 + 1],
      ]),
    );
    expect(first.dates, [_day]);
    expect(second.dates, [_day.add(const Duration(days: 1))]);
  });

  test('a workbook of the 1900 system and a CSV give what they gave', () async {
    final dates = <DateTime>[];
    final import = _Rows((rows) => dates.addAll(rows.map(_dateOf)));
    await _import(
      import,
      _xlsx([
        [_serial1900],
      ], date1904: false),
    );
    await _import(import, _xls([_serial1900 + 0.0], date1904: false));
    await _import(import, utf8.encode('Tgl\n$_serial1900\n'), ExcelType.csv);
    expect(dates, [_day, _day, _day]);
  });

  test('an explicit date1904 wins, on both sides', () async {
    await _import(
      _Rows((rows) {
        expect(
          ExcelDate.toDateTime(_serial1900, date1904: false),
          _day,
          reason: '1900 in a workbook of 1904',
        );
        expect(ExcelDate.fromDateTime(_day, date1904: false), _serial1900);
      }),
      _xlsx([
        [_serial1904],
      ]),
    );
    await _import(
      _Rows((rows) {
        expect(
          ExcelDate.toDateTime(_serial1904, date1904: true),
          _day,
          reason: '1904 in a workbook of 1900',
        );
        expect(ExcelDate.fromDateTime(_day, date1904: true), _serial1904);
      }),
      _xlsx([
        [_serial1900],
      ], date1904: false),
    );
  });

  test('two imports at the same time do not disturb each other', () async {
    final dates = {true: <DateTime>[], false: <DateTime>[]};
    // Each chunk waits until the other import is in its own chunk.
    final arrived = {
      for (final system in [true, false])
        system: List.generate(3, (_) => Completer<void>()),
    };
    Future<void> run(bool date1904) {
      var chunk = 0;
      return _import(
        _Chunks((rows) async {
          final at = chunk++;
          arrived[date1904]![at].complete();
          await arrived[!date1904]![at].future;
          dates[date1904]!.addAll(rows.map(_dateOf));
        }),
        _xlsx([
          List.filled(3, date1904 ? _serial1904 : _serial1900),
        ], date1904: date1904),
      );
    }

    await Future.wait([run(true), run(false)]);
    expect(dates, {
      true: [_day, _day, _day],
      false: [_day, _day, _day],
    });
  });

  test('an import within an import has the system of its own file', () async {
    final dates = <DateTime>[];
    await _import(
      _Rows((rows) async {
        final inner = _Rows((rows) => dates.addAll(rows.map(_dateOf)));
        await _import(inner, utf8.encode('Tgl\n$_serial1900\n'), ExcelType.csv);
        await _import(
          inner,
          _xlsx([
            [_serial1900],
          ], date1904: false),
        );
        dates.addAll(rows.map(_dateOf));
      }),
      _xlsx([
        [_serial1904],
      ]),
    );
    expect(dates, [_day, _day, _day]);
    expect(ExcelDate.toDateTime(_serial1900), _day, reason: 'after it');
  });

  group('what an import of the 1904 system exports is the same day', () {
    Future<DateTime> export(
      FutureOr<List<int>> Function(List<Map<String, Object?>> rows) write,
    ) async {
      late List<int> written;
      await _import(
        _Rows((rows) async => written = await write(rows)),
        _xlsx([
          [_serial1904],
        ]),
      );
      return _written(written);
    }

    test('as a DateTime', () async {
      expect(
        await export(
          (rows) => Excel.raw(
            _Export([_dateOf(rows.first)], (date) => [date]),
            ExcelType.xlsx,
          ),
        ),
        _day,
      );
    });

    test('converted while the export runs', () async {
      expect(
        await export(
          (rows) => Excel.raw(
            _Export(rows, (row) => [_dateOf(row! as Map<String, Object?>)]),
            ExcelType.xlsx,
          ),
        ),
        _day,
      );
    });

    test('as a serial that the export makes', () async {
      expect(
        await export(
          (rows) => Excel.raw(
            _Export([
              _day,
            ], (date) => [ExcelDate.fromDateTime(date! as DateTime)]),
            ExcelType.xlsx,
          ),
        ),
        _day,
      );
    });

    test('with an XlsxWriter of its own', () async {
      expect(
        await export((rows) {
          final writer = XlsxWriter()
            ..startSheet('S')
            ..addRow([_dateOf(rows.first)])
            ..endSheet()
            ..finish();
          return [for (final chunk in writer.take()) ...chunk];
        }),
        _day,
      );
    });
  });

  test('a callback of the transaction has the system of the file', () async {
    final dates = <DateTime>[];
    await _inApp(
      () => Excel.import(
        _Rows((rows) => DB.afterCommit(() => dates.addAll(rows.map(_dateOf)))),
        _xlsx([
          [_serial1904],
        ]),
        type: ExcelType.xlsx,
      ),
    );
    expect(dates, [_day]);
  });

  test('a job that the import dispatches has a system of its own', () async {
    _DateJob.dates.clear();
    _DateJob.serials.clear();
    final dates = <DateTime>[];
    await _inApp(() async {
      // With the sync queue it runs within the import, or as this commits.
      for (final transaction in [false, true]) {
        await Excel.import(
          _Rows((rows) async {
            await Queue.dispatch(const _DateJob(_serial1900));
            dates.add(_dateOf(rows.first));
          }),
          _xlsx([
            [_serial1904],
          ]),
          type: ExcelType.xlsx,
          transaction: transaction,
        );
      }
    });
    expect(dates, [_day, _day], reason: 'the import');
    expect(_DateJob.dates, [_day, _day]);
    expect(_DateJob.serials, [_serial1900, _serial1900]);
  });

  test('serials of another file need date1904: false in the import', () async {
    late DateTime read;
    late DateTime written;
    await _import(
      _Rows((rows) async {
        // The way back gives the same day.
        expect(ExcelDate.toDateTime(ExcelDate.fromDateTime(_day)), _day);
        final other = await Excel.toArray(
          _xlsx([
            [_serial1900],
          ], date1904: false),
          type: ExcelType.xlsx,
          headingRow: true,
        );
        read = ExcelDate.toDateTime(
          other.first.first['tgl']! as num,
          date1904: false,
        );
        final serial = ExcelDate.fromDateTime(_day, date1904: false);
        written = await _written(
          await Excel.raw(
            _Export([serial], (serial) => [serial]),
            ExcelType.xlsx,
          ),
        );
      }),
      _xlsx([
        [_serial1904],
      ]),
    );
    expect(read, _day);
    expect(written, _day);
  });

  test('Excel.date1904 says it for rows that are read elsewhere', () async {
    final xlsx = _xlsx([
      [_serial1904],
    ]);
    final rows = await Excel.toArray(
      xlsx,
      type: ExcelType.xlsx,
      headingRow: true,
    );
    final date1904 = await Excel.date1904(xlsx, type: ExcelType.xlsx);
    expect(date1904, isTrue);
    expect(
      ExcelDate.toDateTime(rows.first.first['tgl']! as num, date1904: date1904),
      _day,
    );
    // An .xls is known by its content, whatever the type says.
    expect(await Excel.date1904(_xls([1]), type: ExcelType.xlsx), isTrue);
    expect(await Excel.date1904(_xls([1], date1904: false)), isFalse);
    expect(
      await Excel.date1904(_xlsx([[]], date1904: false), type: ExcelType.xlsx),
      isFalse,
    );
    expect(
      await Excel.date1904(utf8.encode('Tgl\n1\n'), type: ExcelType.csv),
      isFalse,
    );
  });
}
