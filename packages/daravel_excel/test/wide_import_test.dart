import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/csv.dart';
import 'package:daravel_excel/src/importer.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';
import 'support/wide_imports.dart';

/// Rows of which most is empty: what an import gets of them, and what they
/// cost.
void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_excel_');
    app = Application.configure(basePath: dir.path).withEnv({
      'APP_ENV': 'testing',
      'LOG_LEVEL': 'error',
      'DB_DATABASE': '${dir.path}/app.sqlite',
    }).create();
    await app.boot();
  });

  tearDown(() async {
    await app.shutdown();
    await deleteTempDirectory(dir);
  });

  test('each kind of import gets a key for each column, and null where a row '
      'has no cell', () async {
    final bytes = await workbook(
      '<row><c r="A1" t="str"><v>Name</v></c>'
      '<c r="C1" t="str"><v>First Seen</v></c>'
      '<c r="AZ1" t="str"><v>Far</v></c></row>'
      '<row/>'
      '<row><c t="str"><v>Ayu</v></c></row>'
      '<row><c r="AZ4"><v>7</v></c></row>'
      '<row><c r="BB5"><v>8</v></c></row>',
    );
    Map<String, Object?> row(Map<int, Object?> cells, [int width = 52]) => {
      for (var i = 0; i < width; i++)
        switch (i) {
          0 => 'name',
          2 => 'first_seen',
          51 => 'far',
          _ => '$i',
        }: cells[i],
    };
    final all = [
      row({}),
      row({0: 'Ayu'}),
      row({51: 7}),
      row({53: 8}, 54),
    ];
    // The order of the keys is that of the columns.
    String text(Iterable<Map<String, Object?>> rows) => rows.join('\n');

    await app.run(() async {
      for (final import in wideImports()) {
        await Excel.import(import, bytes, type: ExcelType.xlsx);
        final reason = '${import.runtimeType}';
        if (import is WithValidation) {
          expect(text(import.rows), text([all[2]]), reason: reason);
          expect(import.failed.map((failure) => failure.row), [2, 3, 5]);
          expect(
            text(import.failed.map((failure) => failure.values)),
            text([all[0], all[1], all[3]]),
          );
          expect(import.failed.first.errors, ['The far field is required.']);
        } else {
          expect(text(import.rows), text(all), reason: reason);
        }
      }
      final [sheet] = await Excel.toArray(
        bytes,
        headingRow: true,
        type: ExcelType.xlsx,
      );
      expect(text(sheet), text(all));
      final [plain] = await Excel.toArray(bytes, type: ExcelType.xlsx);
      expect(plain[1], isEmpty);
      expect(plain[2], {'0': 'Ayu'});
      expect(
        text(plain.skip(3)),
        text([
          {for (var i = 0; i < 52; i++) '$i': i == 51 ? 7 : null},
          {for (var i = 0; i < 54; i++) '$i': i == 53 ? 8 : null},
        ]),
      );
    });
  });

  test('a row costs what its cells cost, not the width of the sheet', () async {
    // Compiled, since the compiler takes more memory than the import.
    final child = '${dir.path}/child${Platform.isWindows ? '.exe' : ''}';
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'test/support/wide_child.dart',
      '-o',
      child,
    ]);
    expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    // 20,000 rows of 16,384 places are 2.5 GB when a place is 8 bytes.
    final result = await Process.run(
      child,
      const [],
      environment: {'DART_VM_OPTIONS': '--old_gen_heap_size=200'},
    );
    expect(result.stdout, 'ok\n', reason: '${result.stderr}');
  }, timeout: const Timeout(Duration(minutes: 3)));

  group('a CSV', () {
    test('row that goes on is refused, a long file is not', () async {
      Future<int> read(String text, {int part = 10}) async {
        final bytes = text.codeUnits;
        return parseCsv(
          Stream.fromIterable([
            for (var at = 0; at < bytes.length; at += part)
              bytes.sublist(at, (at + part).clamp(0, bytes.length)),
          ]),
          const CsvSettings(),
          maxRow: 100,
        ).length;
      }

      expect(await read('a,b\n' * 500), 500);
      expect(await read('${'x' * 90}\n' * 5), 5);
      for (final row in ['"${'a\n' * 200}', 'x' * 200, 'x,' * 100]) {
        await expectLater(
          read('a,b\n$row'),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('more than 100 characters'),
            ),
          ),
        );
      }
    });

    test('in memory is read as a file is, a part at a time', () async {
      // Rows and characters across the end of a part, at any place.
      final text = [for (var i = 0; i < 30000; i++) '$i,"é 漢 ""$i""\r\nb"\r\n']
          .join();
      final file = File('${dir.path}/a.csv')..writeAsStringSync(text);
      final parts = await ImportSource.bytes(file.readAsBytesSync())
          .read()
          .map((part) => part.length)
          .toList();
      expect(parts.length, greaterThan(5));
      expect(parts, everyElement(lessThanOrEqualTo(64 * 1024)));
      expect(parts.reduce((a, b) => a + b), file.lengthSync());
      await app.run(() async {
        final [rows] = await Excel.toArray(
          file.readAsBytesSync(),
          type: ExcelType.csv,
        );
        expect(rows, hasLength(30000));
        for (final (i, row) in rows.indexed) {
          expect(row, {'0': i, '1': 'é 漢 "$i"\r\nb'});
        }
      });
    });
  });
}
