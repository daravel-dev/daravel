import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'cells.dart';
import 'concerns.dart';
import 'exporter.dart';
import 'format.dart';
import 'importer.dart';

/// Laravel Excel's `Excel` facade: exports to a download, a disk or bytes,
/// and imports from an upload, a disk or bytes.
///
/// ```dart
/// router.get('/students.xlsx', (_) => Excel.download(StudentsExport(), 'students.xlsx'));
/// await Excel.import(StudentsImport(), request.file('spreadsheet')!);
/// ```
abstract final class Excel {
  /// A streamed download of [export] named [fileName]; its type follows
  /// the extension unless [type] says otherwise.
  static Response download(
    Object export,
    String fileName, {
    ExcelType? type,
    Map<String, String> headers = const {},
  }) {
    final resolved = _type(fileName, type);
    final quoted = fileName.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return Response.stream(
      exportStream(export, resolved),
      contentType: resolved.contentType,
      headers: {
        'content-disposition':
            'attachment; filename="$quoted"; filename*=UTF-8\'\'${Uri.encodeComponent(fileName)}',
        'cache-control': 'no-store',
        ...headers,
      },
    );
  }

  /// Writes [export] to [path] on [disk] (the default disk), streamed:
  /// `Storage.putStream` holds a part at a time, on S3 too.
  static Future<void> store(
    Object export,
    String path, {
    String? disk,
    ExcelType? type,
  }) =>
      Storage.disk(disk)
          .putStream(path, exportStream(export, _type(path, type)));

  /// The file of [export] as bytes, in memory.
  static Future<Uint8List> raw(Object export, ExcelType type) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in exportStream(export, type)) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// The file of [export] as a stream, produced as it is read.
  static Stream<List<int>> stream(Object export, ExcelType type) =>
      exportStream(export, type);

  /// Imports [source]: an [UploadedFile], a path on [disk] (a `String`), or
  /// bytes; its type follows its name unless [type] says otherwise. The
  /// rows are handled in one transaction: a failure leaves nothing behind.
  ///
  /// A legacy `.xls` workbook (Excel 97-2003) is recognised by its first
  /// bytes and read as one, whatever its name or [type]. Another OLE2
  /// compound file (a password-protected workbook, a workbook of Excel
  /// 5.0/95, a `.doc`) throws [UnsupportedSpreadsheetFormatException]
  /// before any row is read.
  static Future<void> import(
    Object import,
    Object source, {
    String? disk,
    ExcelType? type,
    bool transaction = true,
  }) async {
    final (input, name, cleanup) = await _source(source, disk);
    try {
      await runImport(
        import,
        input,
        await _readable(input, name, type),
        transaction: transaction,
        fileName: name.isEmpty ? null : name,
      );
    } finally {
      await cleanup();
    }
  }

  /// The rows of every sheet of [source] (Laravel Excel's `toArray`): a
  /// list per sheet of rows keyed by heading with [WithHeadingRow], by
  /// column index otherwise. A format Daravel does not read throws
  /// [UnsupportedSpreadsheetFormatException], as [import] does.
  static Future<List<List<Map<String, Object?>>>> toArray(
    Object source, {
    bool headingRow = false,
    String? disk,
    ExcelType? type,
  }) async {
    final (input, name, cleanup) = await _source(source, disk);
    try {
      return await readSheets(
        input,
        await _readable(input, name, type),
        headingRow: headingRow,
        fileName: name.isEmpty ? null : name,
      );
    } finally {
      await cleanup();
    }
  }

  /// Whether [source] is a workbook that counts its days from 1904, an
  /// option of Excel for Mac; false for a CSV. Within [import], [ExcelDate]
  /// knows it. For rows that are used elsewhere, such as those of [toArray],
  /// pass it to [ExcelDate.toDateTime].
  static Future<bool> date1904(
    Object source, {
    String? disk,
    ExcelType? type,
  }) async {
    final (input, name, cleanup) = await _source(source, disk);
    try {
      return await readDate1904(
        input,
        await _readable(input, name, type),
        fileName: name.isEmpty ? null : name,
      );
    } finally {
      await cleanup();
    }
  }

  static ExcelType _type(String name, ExcelType? type) =>
      type ??
      ExcelType.fromFileName(name) ??
      (throw ArgumentError(
        'Cannot tell the file type of "$name": pass type: ExcelType.xlsx, '
        'ExcelType.xls or ExcelType.csv.',
      ));

  /// The type to read [input] named [name] as: [ExcelType.xls] when its
  /// first bytes show a legacy workbook, else by [type] or the name.
  static Future<ExcelType> _readable(
    ImportSource input,
    String name,
    ExcelType? type,
  ) async {
    final file = await input.open();
    final bool xls;
    try {
      xls = await isXlsWorkbook(file, fileName: name.isEmpty ? null : name);
    } finally {
      await file.close();
    }
    return xls ? ExcelType.xls : _type(name, type);
  }

  static Future<(ImportSource, String, Future<void> Function())> _source(
    Object source,
    String? disk,
  ) async {
    Future<void> nothing() async {}
    switch (source) {
      case UploadedFile():
        final path = source.path;
        return (
          path != null
              ? ImportSource.path(path)
              : ImportSource.bytes(await source.bytes()),
          source.clientName,
          nothing,
        );
      case String():
        // A file on a disk: copied to a temporary file, since an XLSX is
        // read from its end (the ZIP directory) first.
        final temp = await Directory.systemTemp.createTemp('daravel_excel_');
        final path = '${temp.path}${Platform.pathSeparator}import';
        try {
          final file = await File(path).open(mode: FileMode.writeOnly);
          try {
            await for (final chunk in Storage.disk(disk).readStream(source)) {
              await file.writeFrom(chunk);
            }
          } finally {
            await file.close();
          }
        } on Object {
          await temp.delete(recursive: true);
          rethrow;
        }
        return (
          ImportSource.path(path),
          source,
          () => temp.delete(recursive: true),
        );
      case List<int>():
        return (ImportSource.bytes(source), '', nothing);
      default:
        throw ArgumentError(
          'Excel.import reads an UploadedFile, a path on a disk or bytes, '
          'not ${source.runtimeType}.',
        );
    }
  }
}
