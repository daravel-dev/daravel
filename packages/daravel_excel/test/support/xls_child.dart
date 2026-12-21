import 'dart:io';

import 'package:daravel_excel/daravel_excel.dart';

/// Reads the `.xls` workbook at the path given, in a process of its own so
/// a test can bound its time and memory (the test caps its heap), and
/// prints one line: `ok SHEETS ROWS` (the rows of all sheets) or
/// `error TYPE`.
Future<void> main(List<String> args) async {
  try {
    final sheets = await Excel.toArray(File(args.single).readAsBytesSync());
    final rows = sheets.fold<int>(0, (sum, sheet) => sum + sheet.length);
    stdout.writeln('ok ${sheets.length} $rows');
  } on Object catch (error) {
    stdout.writeln('error ${error.runtimeType}');
  }
}
