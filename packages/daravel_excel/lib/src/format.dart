import 'ole2.dart';
import 'xls_reader.dart';
import 'zip.dart';

/// A file in a format that Daravel does not read, refused before any row
/// is read: a password-protected workbook (which Excel stores in an OLE2
/// compound file, whatever its extension), a workbook of Excel 5.0/95
/// (BIFF5), or another OLE2 file (a `.doc`, a `.ppt`).
///
/// `Excel.import` and `Excel.toArray` read the first bytes of the file
/// before its name, so such a file renamed `.xlsx` or `.csv` is refused
/// the same way. A legacy `.xls` workbook of Excel 97-2003 (BIFF8) is
/// read.
///
/// ```dart
/// try {
///   await Excel.import(StudentsImport(), data.file('spreadsheet'));
/// } on UnsupportedSpreadsheetFormatException catch (e) {
///   throw ValidationException.withMessages({'spreadsheet': [e.message]});
/// }
/// ```
final class UnsupportedSpreadsheetFormatException implements Exception {
  /// The file [fileName] (unknown for bytes) is in [format], which Daravel
  /// does not read; [advice] says what to do instead.
  const UnsupportedSpreadsheetFormatException(
    this.format, {
    this.fileName,
    this.advice = resaveAdvice,
  });

  /// The formats Daravel reads, as the message names them.
  static const String readableFormats =
      '.xlsx (Excel 2007 and later), .xls (Excel 97-2003), .csv and .tsv '
      '(.txt is read as CSV)';

  /// The advice for a workbook of an older Excel, and the default.
  static const String resaveAdvice =
      'Open it in Excel and save it as .xlsx (Excel Workbook).';

  /// The format detected, from the content: `a password-protected
  /// workbook`, `.xls (Excel 5.0/95, BIFF5)`, or `an OLE2 compound file
  /// that is not an Excel workbook`.
  final String format;

  /// The upload's client name or the path on the disk; null for bytes.
  final String? fileName;

  /// What to do with the file instead.
  final String advice;

  /// `Cannot read "posts.xls": it is .xls (Excel 5.0/95, BIFF5), which
  /// Daravel does not read. Daravel reads .xlsx (Excel 2007 and later),
  /// .xls (Excel 97-2003), .csv and .tsv (.txt is read as CSV). Open it in
  /// Excel and save it as .xlsx (Excel Workbook).`
  String get message =>
      'Cannot read ${fileName == null ? 'the file' : '"$fileName"'}: it is '
      '$format, which Daravel does not read. Daravel reads $readableFormats. '
      '$advice';

  @override
  String toString() => 'UnsupportedSpreadsheetFormatException: $message';
}

/// The format of a workbook encrypted with a password to open.
const String passwordProtectedFormat = 'a password-protected workbook';

/// What to do with a workbook encrypted with a password to open.
const String passwordAdvice =
    'Open it in Excel, remove the password (File > Info > Protect '
    'Workbook > Encrypt with Password) and save it as .xlsx.';

/// The format of an OLE2 file without a workbook stream (a `.doc`, a
/// `.ppt`, an `.msg`).
const String _otherOle2 = 'an OLE2 compound file that is not an Excel workbook';

/// Whether [source] is a legacy `.xls` workbook, by its first bytes:
/// false when it does not start with the OLE2 signature. An OLE2 file
/// throws [UnsupportedSpreadsheetFormatException] when it is:
///
/// - a password-protected workbook: the streams `EncryptionInfo` and
///   `EncryptedPackage` (as PhpSpreadsheet's `Xlsx::hasEncryptedPackage`
///   tests);
/// - a workbook of Excel 5.0/95: a `Book` stream and no `Workbook`;
/// - not an Excel workbook: neither stream.
///
/// It is a `.xls` (true) when it has a `Workbook` stream, or when its
/// directory cannot be read (reading it then says why).
///
/// Only the streams at the root count, found as [XlsReader] finds them:
/// by the directory's tree, their names compared without case. A stream
/// of an embedded object (a workbook in a Word document) is in a storage
/// under the root, and does not.
Future<bool> isXlsWorkbook(
  RandomAccessSource source, {
  String? fileName,
}) async {
  final header = await source.read(0, 512);
  if (!CompoundFile.isCompoundFile(header)) {
    return false;
  }
  final Set<String> streams;
  try {
    streams = {
      for (final name in (await CompoundFile.open(source)).streamNames)
        name.toUpperCase(),
    };
  } on XlsFormatException {
    return true;
  }
  if (streams.contains('ENCRYPTIONINFO') &&
      streams.contains('ENCRYPTEDPACKAGE')) {
    throw UnsupportedSpreadsheetFormatException(
      passwordProtectedFormat,
      fileName: fileName,
      advice: passwordAdvice,
    );
  }
  if (streams.contains('WORKBOOK')) {
    return true;
  }
  if (streams.contains('BOOK')) {
    throw UnsupportedSpreadsheetFormatException(
      XlsReader.biff5Format,
      fileName: fileName,
    );
  }
  throw UnsupportedSpreadsheetFormatException(
    _otherOle2,
    fileName: fileName,
    advice:
        'If it holds a spreadsheet, open that in Excel and save it as .xlsx '
        '(Excel Workbook).',
  );
}
