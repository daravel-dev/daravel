import 'dart:typed_data';

import 'zip.dart';

/// A file in a format that Daravel does not read, refused before any row
/// is read: a legacy `.xls` workbook (Excel 97-2003, BIFF8 in an OLE2
/// compound file), a password-protected workbook (which Excel also
/// stores in an OLE2 compound file, whatever its extension), or another
/// OLE2 file (a `.doc`, a `.ppt`).
///
/// `Excel.import` and `Excel.toArray` read the first bytes of the file
/// before its name, so a `.xls` renamed `.xlsx` or `.csv` is refused the
/// same way. Laravel Excel reads `.xls` and Daravel does not: validate
/// uploads with `mimes(['xlsx', 'csv', 'txt'])`, which also reads the
/// content, and `extensions(['xlsx', 'csv', 'tsv', 'txt'])`, which reads
/// the name, to answer a 422 instead.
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
      '.xlsx (Excel 2007 and later), .csv and .tsv (.txt is read as CSV)';

  /// The advice for a legacy `.xls` workbook, and the default.
  static const String resaveAdvice =
      'Open it in Excel and save it as .xlsx (Excel Workbook).';

  /// The format detected. From the content: `.xls (Excel 97-2003,
  /// BIFF8)`, `a password-protected workbook`, or `an OLE2 compound file
  /// that is not an Excel workbook`. From a name without the OLE2
  /// signature: `.xls (Excel 97-2003), by its name` or `.xlt (Excel
  /// 97-2003), by its name`.
  final String format;

  /// The upload's client name or the path on the disk; null for bytes.
  final String? fileName;

  /// What to do with the file instead.
  final String advice;

  /// `Cannot read "posts.xls": it is .xls (Excel 97-2003, BIFF8), which
  /// Daravel does not read. Daravel reads .xlsx (Excel 2007 and later),
  /// .csv and .tsv (.txt is read as CSV). Open it in Excel and save it as
  /// .xlsx (Excel Workbook).`
  String get message =>
      'Cannot read ${fileName == null ? 'the file' : '"$fileName"'}: it is '
      '$format, which Daravel does not read. Daravel reads $readableFormats. '
      '$advice';

  @override
  String toString() => 'UnsupportedSpreadsheetFormatException: $message';
}

/// The signature of an OLE2 compound file, the container of `.xls`
/// (BIFF8) workbooks and of password-protected workbooks.
const List<int> _ole2Signature = [
  0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, //
];

/// The sectors read at most from each chain, the DIFAT's and the
/// directory's: a defence against a chain that loops (a 4 KB sector of
/// version 4 holds 32 directory entries, a 512-byte one of version 3,
/// four).
const int _maxSectors = 1024;

/// The format of a workbook encrypted with a password to open.
const String _passwordProtected = 'a password-protected workbook';

/// The format of a legacy Excel workbook.
const String _xls = '.xls (Excel 97-2003, BIFF8)';

/// The format of an OLE2 file without a workbook stream (a `.doc`, a
/// `.ppt`, an `.msg`).
const String _otherOle2 = 'an OLE2 compound file that is not an Excel workbook';

/// Throws [UnsupportedSpreadsheetFormatException] when [source] starts
/// with the OLE2 signature:
///
/// - a password-protected workbook when its directory has the streams
///   `EncryptionInfo` and `EncryptedPackage` (as PhpSpreadsheet's
///   `Xlsx::hasEncryptedPackage` tests);
/// - `.xls` when it has a `Workbook` or `Book` stream, or when its
///   directory cannot be read;
/// - an OLE2 file that is not an Excel workbook otherwise.
///
/// Reads the 512-byte header, then, for an OLE2 file, its DIFAT, FAT and
/// directory.
Future<void> refuseUnsupported(
  RandomAccessSource source, {
  String? fileName,
}) async {
  final header = await source.read(0, 512);
  if (header.length < _ole2Signature.length) {
    return;
  }
  for (var i = 0; i < _ole2Signature.length; i++) {
    if (header[i] != _ole2Signature[i]) {
      return;
    }
  }
  final streams = await _directoryStreams(source, header);
  if (streams != null &&
      streams.contains('EncryptionInfo') &&
      streams.contains('EncryptedPackage')) {
    throw UnsupportedSpreadsheetFormatException(
      _passwordProtected,
      fileName: fileName,
      advice:
          'Open it in Excel, remove the password (File > Info > Protect '
          'Workbook > Encrypt with Password) and save it as .xlsx.',
    );
  }
  if (streams == null ||
      streams.contains('Workbook') ||
      streams.contains('Book')) {
    throw UnsupportedSpreadsheetFormatException(_xls, fileName: fileName);
  }
  throw UnsupportedSpreadsheetFormatException(
    _otherOle2,
    fileName: fileName,
    advice:
        'If it holds a spreadsheet, open that in Excel and save it as .xlsx '
        '(Excel Workbook).',
  );
}

/// The names of the streams (entries of type 2; storages are left out)
/// in the directory of the OLE2 file whose header is [header], or null
/// when not one directory sector can be read. A chain that leaves the
/// file or loops ends the walk with the names found so far.
Future<Set<String>?> _directoryStreams(
  RandomAccessSource source,
  Uint8List header,
) async {
  if (header.length < 512) {
    return null;
  }
  final fields = ByteData.sublistView(header);
  final shift = fields.getUint16(30, Endian.little);
  if (shift != 9 && shift != 12) {
    return null;
  }
  final sectorSize = 1 << shift;
  final perSector = sectorSize ~/ 4;
  final size = await source.length();
  int offset(int sector) => (sector + 1) * sectorSize;
  // A sector number past the end of the file (the free and end-of-chain
  // markers included) ends a walk.
  bool inFile(int sector) => offset(sector) + sectorSize <= size;
  Future<ByteData> sectorAt(int sector) async =>
      ByteData.sublistView(await source.read(offset(sector), sectorSize));

  // Where the FAT's sectors are: the first 109 in the header, the others
  // in the DIFAT's chain of sectors (past about 7 MB with 512-byte
  // sectors), each listing perSector - 1 and then the next.
  final fat = [
    for (var i = 0; i < 109; i++) fields.getUint32(76 + i * 4, Endian.little),
  ];
  var difat = fields.getUint32(68, Endian.little);
  var difatRead = 0;
  Future<int?> fatSector(int index) async {
    while (index >= fat.length) {
      if (difatRead >= _maxSectors || !inFile(difat)) {
        return null;
      }
      final list = await sectorAt(difat);
      difatRead++;
      for (var i = 0; i < perSector - 1; i++) {
        fat.add(list.getUint32(i * 4, Endian.little));
      }
      difat = list.getUint32(sectorSize - 4, Endian.little);
    }
    return fat[index];
  }

  Future<int?> next(int sector) async {
    final holder = await fatSector(sector ~/ perSector);
    if (holder == null || !inFile(holder)) {
      return null;
    }
    final entry = await source.read(
      offset(holder) + (sector % perSector) * 4,
      4,
    );
    return entry.length < 4
        ? null
        : ByteData.sublistView(entry).getUint32(0, Endian.little);
  }

  Set<String>? streams;
  int? sector = fields.getUint32(48, Endian.little);
  for (var read = 0; read < _maxSectors; read++) {
    if (sector == null || !inFile(sector)) {
      break;
    }
    final entries = await sectorAt(sector);
    streams ??= {};
    for (var at = 0; at + 128 <= entries.lengthInBytes; at += 128) {
      final length = entries.getUint16(at + 64, Endian.little);
      if (entries.getUint8(at + 66) != 2 ||
          length < 2 ||
          length > 64 ||
          length.isOdd) {
        continue;
      }
      streams.add(
        String.fromCharCodes([
          for (var c = 0; c < length - 2; c += 2)
            entries.getUint16(at + c, Endian.little),
        ]),
      );
    }
    sector = await next(sector);
  }
  return streams;
}
