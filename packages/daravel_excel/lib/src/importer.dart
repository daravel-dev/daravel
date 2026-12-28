import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:daravel/daravel.dart';

import 'cells.dart';
import 'concerns.dart';
import 'csv.dart';
import 'exporter.dart';
import 'failure.dart';
import 'names.dart';
import 'row_values.dart';
import 'xls_reader.dart';
import 'sheet_rows.dart';
import 'sparse_cells.dart';
import 'xlsx_reader.dart';
import 'zip.dart';

/// Where an import reads from: a file on disk or bytes in memory.
final class ImportSource {
  /// The file at [path].
  ImportSource.path(this.path) : bytes = null;

  /// The file's [bytes].
  ImportSource.bytes(List<int> this.bytes) : path = null;

  /// The file's path, or null for bytes.
  final String? path;

  /// The file's bytes, or null for a path.
  final List<int>? bytes;

  /// The file for random access.
  Future<RandomAccessSource> open() async => path != null
      ? await RandomAccessSource.file(path!)
      : RandomAccessSource.bytes(bytes!);

  /// The file's bytes as a stream, a part at a time: the rows of a CSV are
  /// made of one part before the first of them is handed on.
  Stream<List<int>> read() => path != null
      ? File(path!).openRead()
      : Stream.fromIterable(_parts(bytes!));

  static Iterable<List<int>> _parts(List<int> bytes) sync* {
    const size = 64 * 1024;
    for (var at = 0; at < bytes.length; at += size) {
      yield bytes.sublist(at, math.min(bytes.length, at + size));
    }
  }
}

/// A workbook's sheets and their rows, of an `.xlsx` or an `.xls`.
typedef _Workbook = ({
  List<SheetInfo> sheets,
  bool date1904,
  Stream<SheetRow> Function(SheetInfo sheet) rows,
  Future<void> Function() close,
});

/// The workbook of [type] in [source]; the file is closed when it is not
/// one. [fileName] goes into the message of an
/// [UnsupportedSpreadsheetFormatException].
Future<_Workbook> _openWorkbook(
  ImportSource source,
  ExcelType type,
  String? fileName,
) async {
  final file = await source.open();
  try {
    if (type == ExcelType.xls) {
      final reader = await XlsReader.open(file, fileName: fileName);
      return (
        sheets: reader.sheets,
        date1904: reader.date1904,
        rows: reader.rows,
        close: reader.close,
      );
    }
    final reader = await XlsxReader.open(file);
    return (
      sheets: reader.sheets,
      date1904: reader.date1904,
      rows: reader.rows,
      close: reader.close,
    );
  } catch (_) {
    await file.close();
    rethrow;
  }
}

/// Runs [import] over [source] of [type], in one database transaction
/// unless [transaction] is false; [fileName] names the file in a format
/// error.
Future<void> runImport(
  Object import,
  ImportSource source,
  ExcelType type, {
  bool transaction = true,
  String? fileName,
}) async {
  final dates = DateSystem();
  Future<void> body() async {
    if (type == ExcelType.xlsx || type == ExcelType.xls) {
      final reader = await _openWorkbook(source, type, fileName);
      dates.date1904 = reader.date1904;
      try {
        for (final (sheetImport, sheet) in _selectSheets(
          import,
          reader.sheets,
        )) {
          await _importRows(
            sheetImport,
            reader.rows(sheet).map((row) => (row.number, row.cells)),
          );
        }
      } finally {
        await reader.close();
      }
      return;
    }
    final target = import is WithMultipleSheetImports
        ? (import.sheets()[0] ?? import.sheets().values.first)
        : import;
    final settings = target is WithCustomCsvSettings
        ? target.getCsvSettings()
        : (type == ExcelType.tsv ? CsvSettings.tsv : const CsvSettings());
    var number = 0;
    await _importRows(
      target,
      parseCsv(
        source.read(),
        settings,
      ).map((cells) => (++number, [for (final cell in cells) _csvValue(cell)])),
    );
  }

  // Around the transaction, for the callbacks that wait for its end.
  await dates.run(() => transaction ? DB.transaction(body) : body());
}

/// Whether [source] is a workbook of the 1904 date system
/// (`Excel.date1904`).
Future<bool> readDate1904(
  ImportSource source,
  ExcelType type, {
  String? fileName,
}) async {
  if (type != ExcelType.xlsx && type != ExcelType.xls) {
    return false;
  }
  final reader = await _openWorkbook(source, type, fileName);
  await reader.close();
  return reader.date1904;
}

/// Every sheet's rows (`Excel.toArray`): keyed by the first row's
/// headings when [headingRow], by column index otherwise.
Future<List<List<Map<String, Object?>>>> readSheets(
  ImportSource source,
  ExcelType type, {
  required bool headingRow,
  String? fileName,
}) async {
  final sheets = <List<Map<String, Object?>>>[];
  if (type == ExcelType.xlsx || type == ExcelType.xls) {
    final reader = await _openWorkbook(source, type, fileName);
    try {
      for (final sheet in reader.sheets) {
        final collector = _SheetCollector(headingRow);
        await _importRows(
          collector,
          reader.rows(sheet).map((row) => (row.number, row.cells)),
        );
        sheets.add(collector.rows);
      }
    } finally {
      await reader.close();
    }
    return sheets;
  }
  final collector = _SheetCollector(headingRow);
  var number = 0;
  await _importRows(
    collector,
    parseCsv(
      source.read(),
      type == ExcelType.tsv ? CsvSettings.tsv : const CsvSettings(),
    ).map((cells) => (++number, [for (final cell in cells) _csvValue(cell)])),
  );
  return [collector.rows];
}

final class _SheetCollector with WithHeadingRow implements ToCollection {
  _SheetCollector(this.heading);
  final bool heading;
  List<Map<String, Object?>> rows = const [];

  @override
  int headingRow() => heading ? 1 : 0;

  @override
  void collection(List<Map<String, Object?>> rows) => this.rows = rows;
}

Iterable<(Object, SheetInfo)> _selectSheets(
  Object import,
  List<SheetInfo> sheets,
) sync* {
  if (sheets.isEmpty) {
    return;
  }
  SheetInfo? find(Object key) => switch (key) {
    final int index when index >= 0 && index < sheets.length => sheets[index],
    final String name => sheets.where((s) => s.name == name).firstOrNull,
    _ => null,
  };
  if (import is WithMultipleSheetImports) {
    for (final MapEntry(:key, :value) in import.sheets().entries) {
      final sheet = find(key);
      if (sheet == null) {
        throw StateError('The workbook has no sheet $key.');
      }
      yield (value, sheet);
    }
    return;
  }
  final key = import is WithSheetSelection ? import.sheet : 0;
  yield (
    import,
    find(key) ?? (throw StateError('The workbook has no sheet $key.')),
  );
}

/// A CSV field as PhpSpreadsheet's CSV reader and default value binder
/// read it: `true` and `false` in any case are booleans; numeric text is a
/// number (a float with `.` or an exponent), except with a leading zero
/// (`0123`) or an integer past fifteen nines, which stay text.
Object? _csvValue(String text) {
  if (text.isEmpty) {
    return null;
  }
  switch (text.toLowerCase()) {
    case 'true':
      return true;
    case 'false':
      return false;
  }
  if (!_numeric.hasMatch(text)) {
    return text;
  }
  final digits = text.replaceFirst(RegExp('^[+-]+'), '');
  if (digits.length > 1 && digits[0] == '0' && digits[1] != '.') {
    return text;
  }
  final decimal = text.contains(RegExp('[eE.]'));
  final value = double.tryParse(text);
  if (value == null || !value.isFinite) {
    return text;
  }
  if (!decimal) {
    return value.abs() > 999999999999999 ? text : int.parse(text);
  }
  return value;
}

final RegExp _numeric = RegExp(
  r'^[+-]?(\d+\.?\d*|\d*\.?\d+)([Ee][-+]?[0-2]?\d{1,3})?$',
);

Future<void> _importRows(
  Object import,
  Stream<(int, List<Object?>)> rows,
) async {
  if (import is! ToModel && import is! ToCollection && import is! OnEachRow) {
    throw ArgumentError(
      '${import.runtimeType} is not an import: implement ToModel, '
      'ToCollection or OnEachRow.',
    );
  }
  final headingRow = import is WithHeadingRow ? import.headingRow() : 0;
  final startRow = import is WithStartRow ? import.startRow() : headingRow + 1;
  final limit = import is WithLimit ? import.limit() : null;
  final chunkSize = import is WithChunkReading
      ? import.chunkSize
      : import is ToCollection
      ? null
      : import is WithBatchInserts
      ? import.batchSize
      : 1000;
  var headings = Headings.none;
  var taken = 0;
  var chunk = <ExcelRow>[];

  await for (final (number, cells) in rows) {
    if (number == headingRow) {
      headings = Headings(cells, _headingKeys());
      continue;
    }
    if (number < startRow) {
      continue;
    }
    if (limit != null && taken >= limit) {
      break;
    }
    if (import is SkipsEmptyRows &&
        filledCells(
          cells,
        ).every((cell) => cell.$2 is String && '${cell.$2}'.trim().isEmpty)) {
      continue;
    }
    taken++;
    chunk.add(ExcelRow(number, RowValues(headings, cells)));
    if (chunkSize != null && chunk.length >= chunkSize) {
      await _handle(import, chunk);
      chunk = [];
    }
  }
  if (chunk.isNotEmpty) {
    await _handle(import, chunk);
  }
}

/// Laravel Excel's `slug` heading formatter; an empty heading is keyed by
/// its column index. A text is made a key once: an XLSX file has it once as
/// well, and all the cells of a row may refer to it.
String Function(Object? cell, int index) _headingKeys() {
  final slugs = <String, String>{};
  final places = HeadingPlaces();
  return (cell, index) {
    final text = cell == null ? '' : '$cell';
    var slug = slugs[text];
    if (slug == null) {
      places.add(text);
      slugs[text] = slug = Str.slug(text.trim(), separator: '_');
    }
    return slug.isEmpty ? '$index' : slug;
  };
}

Future<void> _handle(Object import, List<ExcelRow> rows) async {
  // `import` is narrowed below; these keep its other contracts reachable.
  final Object any = import;
  var valid = rows;
  if (import is WithValidation) {
    final failures = <Failure>[];
    final failed = <int>{};
    final rules = {
      for (final MapEntry(:key, :value) in import.rules().entries)
        key.startsWith('*.') ? key.substring(2) : key: value,
    };
    final messages = any is WithCustomValidationMessages
        ? any.customValidationMessages()
        : const <String, String>{};
    final attributes = any is WithCustomValidationAttributes
        ? any.customValidationAttributes()
        : const <String, String>{};
    for (final row in rows) {
      final errors = await Validator(
        row.values,
        rules,
        messages: {
          for (final MapEntry(:key, :value) in messages.entries)
            key.startsWith('*.') ? key.substring(2) : key: value,
        },
        attributes: {
          for (final MapEntry(:key, :value) in attributes.entries)
            key.startsWith('*.') ? key.substring(2) : key: value,
        },
        container: Container.current,
      ).run();
      for (final MapEntry(:key, :value) in errors.entries) {
        failures.add(Failure(row.index, key, value, row.values));
        failed.add(row.index);
      }
    }
    if (failures.isNotEmpty) {
      if (any is! SkipsOnFailure) {
        throw ExcelValidationException(failures);
      }
      any.onFailure(failures);
      valid = [
        for (final row in rows)
          if (!failed.contains(row.index)) row,
      ];
    }
  }
  switch (import) {
    case ToModel():
      final batch = any is WithBatchInserts ? any.batchSize : 0;
      final pending = <Model>[];
      for (final row in valid) {
        final model = await import.model(row.values);
        if (model == null || model.exists) {
          continue;
        }
        if (batch > 0) {
          pending.add(model);
          if (pending.length >= batch) {
            await _insert(pending);
            pending.clear();
          }
        } else {
          await model.save();
        }
      }
      await _insert(pending);
    case ToCollection():
      await import.collection([for (final row in valid) row.values]);
    case OnEachRow():
      for (final row in valid) {
        await import.onRow(row);
      }
  }
}

/// One `INSERT` per model type, as Laravel Excel's batch inserts do (no
/// model events, attributes as set).
Future<void> _insert(List<Model> models) async {
  final byDefinition = <ModelDefinition<Model>, List<Map<String, Object?>>>{};
  for (final model in models) {
    byDefinition
        .putIfAbsent(model.modelDefinition, () => [])
        .add(Map.of(model.attributes));
  }
  for (final MapEntry(:key, :value) in byDefinition.entries) {
    await key.query().builder.insert(value);
  }
}
