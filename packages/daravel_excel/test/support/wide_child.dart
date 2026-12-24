import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/importer.dart';

import '../../../daravel/test/support/temp_directory.dart';
import 'wide_imports.dart';

/// Imports sheets of [rows] rows that are as wide as a sheet can be and have
/// one cell each, or a heading there and no cell, in each way there is. Prints
/// `ok`; needs far more memory than the test gives it when a row costs its
/// width.
Future<void> main() async {
  const rows = 20000;
  final dir = Directory.systemTemp.createTempSync('daravel_excel_wide');
  final app = Application.configure(basePath: dir.path)
      .withEnv({'APP_ENV': 'testing', 'LOG_LEVEL': 'error'})
      .create();
  await app.boot();
  try {
    await app.run(() async {
      for (final row in ['<row/>', '<row><c r="XFD1"><v>7</v></c></row>']) {
        final bytes = await workbook(
          '<row><c r="A1" t="str"><v>Name</v></c>'
          '<c r="XFD1" t="str"><v>Far</v></c></row>${row * rows}',
        );
        for (final import in wideImports()) {
          // Without a transaction: a compiled program has no SQLite here.
          await runImport(
            import,
            ImportSource.bytes(bytes),
            ExcelType.xlsx,
            transaction: false,
          );
          final read = import.count;
          if (read != rows) {
            throw StateError('${import.runtimeType} read $read rows.');
          }
        }
        for (final headingRow in [true, false]) {
          final [sheet] = await Excel.toArray(
            bytes,
            headingRow: headingRow,
            type: ExcelType.xlsx,
          );
          if (sheet.length != (headingRow ? rows : rows + 1)) {
            throw StateError('toArray read ${sheet.length} rows.');
          }
        }
      }
    });
    stdout.writeln('ok');
  } finally {
    await app.shutdown();
    await deleteTempDirectory(dir);
  }
}
