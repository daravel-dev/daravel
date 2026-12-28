import 'dart:collection';
import 'dart:typed_data';

import 'format.dart';
import 'ole2.dart';
import 'sheet_rows.dart';
import 'xlsx_reader.dart';
import 'zip.dart';

/// Reads a legacy Excel 97-2003 workbook (`.xls`: BIFF8 records in the
/// `Workbook` stream of an OLE2 compound file): its worksheets in order,
/// and each one's rows, as [XlsxReader] reads an `.xlsx`.
///
/// Values come as they do from an `.xlsx`: a number as an `int` when it is
/// whole, else a `double` (a date cell is its serial number; see
/// `ExcelDate`), a boolean as a `bool`, text as a `String`, a formula as
/// the result Excel saved with it and an error cell as its text
/// (`#DIV/0!`). Formats, styles, charts and macros are not read. Chart
/// sheets and macro sheets are left out of [sheets].
///
/// A workbook saved by Excel 5.0/95 (BIFF5) or encrypted with a password
/// throws [UnsupportedSpreadsheetFormatException]; a damaged one,
/// [XlsFormatException].
///
/// Unlike [XlsxReader], it reads the `Workbook` stream into memory whole
/// (at most [maxStreamBytes]), and a sheet's cells before its first row:
/// a BIFF8 sheet holds at most 65,536 rows of 256 columns, and the file
/// itself is rarely more than a few megabytes.
final class XlsReader {
  XlsReader._(
    this._source,
    this._stream,
    this.sheets,
    this._offsets,
    this._shared,
    this.date1904,
  );

  final RandomAccessSource _source;
  final Uint8List _stream;

  /// The workbook's worksheets.
  final List<SheetInfo> sheets;

  /// Where each sheet's records start in [_stream], and where they must
  /// end: where the next sheet in the stream starts, or the stream's end.
  final Map<SheetInfo, (int, int)> _offsets;

  final List<String> _shared;

  /// Whether the workbook counts its dates from 1904 (an option of Excel
  /// for Mac): its date serials are then 1,462 days lower than in the
  /// 1900 system. Pass it to `ExcelDate.toDateTime`, which knows it only
  /// within an import.
  final bool date1904;

  /// The largest `Workbook` stream read: a defence against a file that
  /// claims a huge one.
  static const int maxStreamBytes = 256 * 1024 * 1024;

  /// The most sheets a workbook may list (its BOUNDSHEET records, chart
  /// and macro sheets included). Excel sets no limit but memory; a
  /// workbook that lists more is an [XlsFormatException].
  static const int maxSheets = 1024;

  /// The most cells a reader makes across the sheets it reads, each row
  /// counted up to its last cell (the empty ones before it included) and
  /// each row once more: 4,194,304, 32 MiB of cells, such as 65,536 rows
  /// of 63 columns. A workbook past it is an [XlsFormatException]: one
  /// NUMBER record of 18 bytes in the last column of a row makes 256.
  static const int maxCells = 4 * 1024 * 1024;

  /// The most strings the workbook's shared string table (its SST
  /// record) may list: [maxCells], since no read makes more cells than
  /// that to hold them. A workbook that lists more is an
  /// [XlsFormatException]: a string of no characters takes three bytes,
  /// so a 256 MiB stream could otherwise list 89 million of them.
  static const int maxSharedStrings = maxCells;

  /// The cells made so far, against [maxCells].
  int _cells = 0;

  /// Opens the workbook in [source] (closed by [close]). [fileName] goes
  /// into the message of an [UnsupportedSpreadsheetFormatException].
  static Future<XlsReader> open(
    RandomAccessSource source, {
    String? fileName,
  }) async {
    final file = await CompoundFile.open(source);
    final stream = await file.stream('Workbook', maxBytes: maxStreamBytes);
    if (stream == null) {
      if (file.streamNames.any((n) => n.toUpperCase() == 'BOOK')) {
        throw UnsupportedSpreadsheetFormatException(
          biff5Format,
          fileName: fileName,
        );
      }
      throw const XlsFormatException(
        'Not an Excel workbook: the compound file has no Workbook stream.',
      );
    }
    final records = _Records(stream);
    final first = records.next(0);
    if (first == null || first.type != _bof) {
      throw const XlsFormatException(
        'The Workbook stream does not start '
        'with a BOF record.',
      );
    }
    if (first.length < 4 || records.uint16(first.start) != 0x0600) {
      throw UnsupportedSpreadsheetFormatException(
        biff5Format,
        fileName: fileName,
      );
    }
    final sheets = <SheetInfo>[];
    final starts = Map<SheetInfo, int>.identity();
    // Every BOUNDSHEET's offset, chart and macro sheets included.
    final positions = <int>[];
    var shared = const <String>[];
    var date1904 = false;
    var at = first.end;
    while (true) {
      final record = records.next(at);
      if (record == null) {
        throw const XlsFormatException(
          'The workbook globals end without an EOF record.',
        );
      }
      switch (record.type) {
        case _eof:
          final ends = _sheetEnds(positions, record.end, stream.length);
          // A dialog sheet is listed as a worksheet (kind 0): its WSBOOL
          // tells them apart. Its offset still bounds the sheets around it.
          sheets.removeWhere((sheet) {
            final start = starts[sheet]!;
            if (!_isDialog(records, start, ends[start]!)) {
              return false;
            }
            starts.remove(sheet);
            return true;
          });
          final offsets = Map<SheetInfo, (int, int)>.identity()
            ..addAll({
              for (final MapEntry(key: sheet, value: start) in starts.entries)
                sheet: (start, ends[start]!),
            });
          return XlsReader._(source, stream, sheets, offsets, shared, date1904);
        case _filePass:
          throw UnsupportedSpreadsheetFormatException(
            passwordProtectedFormat,
            fileName: fileName,
            advice: passwordAdvice,
          );
        case _boundSheet:
          if (record.length < 8) {
            throw const XlsFormatException('A BOUNDSHEET record is too short.');
          }
          final position = records.uint32(record.start);
          if (positions.length == maxSheets) {
            throw const XlsFormatException(
              'The workbook lists more than $maxSheets sheets.',
            );
          }
          positions.add(position);
          final kind = stream[record.start + 5];
          final name = _shortString(stream, record.start + 6, record.end);
          // 0 a worksheet (or a dialog sheet); 1 a macro sheet, 2 a chart,
          // 6 a VB module: no cells to import.
          if (kind == 0) {
            final sheet = SheetInfo(name, name);
            sheets.add(sheet);
            starts[sheet] = position;
          }
        case _sst:
          shared = _sharedStrings(records, record);
        case _dateMode:
          _need(record, 2);
          final mode = records.uint16(record.start);
          if (mode > 1) {
            throw XlsFormatException(
              'A DATEMODE record says $mode: it is 0 (1900) or 1 (1904).',
            );
          }
          date1904 = mode == 1;
      }
      at = records.endWithContinues(record);
    }
  }

  /// The rows of [sheet], in order, with their row numbers from 1: each
  /// row that holds a cell or a row record, as an `.xlsx` lists its
  /// rows, with `null` for empty cells.
  Stream<SheetRow> rows(SheetInfo sheet) async* {
    final bounds = _offsets[sheet];
    if (bounds == null) {
      throw ArgumentError.value(
        sheet.name,
        'sheet',
        'Not a sheet of this '
            'workbook',
      );
    }
    final (offset, end) = bounds;
    final records = _Records(_stream);
    final bof = records.next(offset);
    if (bof == null || bof.type != _bof) {
      throw XlsFormatException(
        'The sheet "${sheet.name}" does not start with a BOF record.',
      );
    }
    final rows = SplayTreeMap<int, List<Object?>>();
    void count(int cells) {
      _cells += cells;
      if (_cells > maxCells) {
        throw const XlsFormatException(
          'The workbook holds more than $maxCells cells.',
        );
      }
    }

    List<Object?> rowOf(int index) => rows.putIfAbsent(index, () {
      count(1);
      return <Object?>[];
    });

    void checkColumn(int column) {
      if (column >= _maxColumns) {
        throw XlsFormatException(
          'A cell is in column ${column + 1}, past the $_maxColumns columns '
          'of a BIFF8 sheet.',
        );
      }
    }

    void put(int row, int column, Object? value) {
      // Checked before the row grows: a column of 65,535 would make a row
      // of as many cells.
      checkColumn(column);
      final cells = rowOf(row);
      if (value == null) {
        return;
      }
      if (cells.length <= column) {
        count(column + 1 - cells.length);
      }
      while (cells.length <= column) {
        cells.add(null);
      }
      cells[column] = value;
    }

    var at = bof.end;
    // Embedded substreams (a chart inside the sheet) are skipped to their
    // own EOF.
    var depth = 0;
    while (true) {
      // Not past the next sheet: a sheet read to the end of the stream
      // for each of a thousand BOFs would read it a thousand times. (A
      // record at the bound, or a BOF across it, ends past it too.)
      final record = records.next(at);
      if (record == null || record.end > end) {
        throw XlsFormatException(
          'The sheet "${sheet.name}" ends without an EOF record before the '
          'next sheet.',
        );
      }
      at = record.end;
      if (record.type == _bof) {
        depth++;
        continue;
      }
      if (record.type == _eof) {
        if (depth == 0) {
          break;
        }
        depth--;
        continue;
      }
      if (depth > 0) {
        continue;
      }
      final start = record.start;
      if (record.length < 6 && _cellTypes.contains(record.type)) {
        throw XlsFormatException(
          'A cell record (0x${record.type.toRadixString(16)}) is too short.',
        );
      }
      switch (record.type) {
        case _row:
          // The row, its first column and one past its last (equal for a
          // row of no cells), and ten bytes of its height and format.
          _need(record, 16);
          final first = records.uint16(start + 2);
          final pastLast = records.uint16(start + 4);
          if (first >= _maxColumns ||
              pastLast > _maxColumns ||
              first > pastLast) {
            throw XlsFormatException(
              'A ROW record spans columns $first to $pastLast, not within '
              'the $_maxColumns columns of a BIFF8 sheet.',
            );
          }
          rowOf(records.uint16(start));
        case _number:
          _need(record, 14);
          put(
            records.uint16(start),
            records.uint16(start + 2),
            _whole(records.float64(start + 6)),
          );
        case _rk:
          _need(record, 10);
          put(
            records.uint16(start),
            records.uint16(start + 2),
            _rkValue(records.uint32(start + 6)),
          );
        case _mulRk:
          // The row, the first column, six bytes per cell (a format and
          // an RK number), the last column.
          final row = records.uint16(start);
          final first = records.uint16(start + 2);
          final count = (record.length - 6) ~/ 6;
          // Two cells at least: one is an RK record.
          if (count < 2 ||
              (record.length - 6) % 6 != 0 ||
              records.uint16(record.end - 2) != first + count - 1) {
            throw const XlsFormatException(
              'A MULRK record\'s cells do not match its columns.',
            );
          }
          for (var i = 0; i < count; i++) {
            put(row, first + i, _rkValue(records.uint32(start + 6 + i * 6)));
          }
        case _labelSst:
          _need(record, 10);
          final index = records.uint32(start + 6);
          if (index >= _shared.length) {
            throw XlsFormatException(
              'A cell refers to shared string $index of ${_shared.length}.',
            );
          }
          put(records.uint16(start), records.uint16(start + 2), _shared[index]);
        case _label || _rString:
          // Its CONTINUE records come next, and the loop skips them.
          put(
            records.uint16(start),
            records.uint16(start + 2),
            _Strings(records, record, 6).next(),
          );
        case _boolErr:
          _need(record, 8);
          final value = _stream[start + 6];
          put(
            records.uint16(start),
            records.uint16(start + 2),
            _stream[start + 7] == 0 ? value != 0 : _errorText(value),
          );
        case _formula:
          _need(record, 20);
          final row = records.uint16(start);
          final column = records.uint16(start + 2);
          if (records.uint16(start + 12) != 0xFFFF) {
            put(row, column, _whole(records.float64(start + 6)));
            break;
          }
          switch (_stream[start + 6]) {
            case 0:
              // A text result: the STRING record after it (and after a
              // shared formula or array record of its own) holds it.
              // Missing, it is damage, not an empty cell: empty text is a
              // result of its own (3).
              final text = _formulaString(records, record.end);
              if (text == null) {
                throw const XlsFormatException(
                  'A FORMULA record with a text result has no STRING record '
                  'after it.',
                );
              }
              put(row, column, text);
            case 1:
              put(row, column, _stream[start + 8] != 0);
            case 2:
              put(row, column, _errorText(_stream[start + 8]));
            case 3:
              put(row, column, '');
          }
        case _blank:
          checkColumn(records.uint16(start + 2));
          rowOf(records.uint16(start));
        case _mulBlank:
          // The row, the first column, two bytes per cell (a format), the
          // last column. MS-XLS asks for two cells at least, but xlwt
          // writes one for the second cell of a merged pair: one is read.
          final first = records.uint16(start + 2);
          final last = records.uint16(record.end - 2);
          final cellCount = (record.length - 6) ~/ 2;
          if ((record.length - 6) % 2 != 0 ||
              cellCount == 0 ||
              last != first + cellCount - 1) {
            throw const XlsFormatException(
              'A MULBLANK record\'s cells do not match its columns.',
            );
          }
          checkColumn(last);
          rowOf(records.uint16(start));
      }
    }
    for (final MapEntry(:key, :value) in rows.entries) {
      yield SheetRow(key + 1, value);
    }
  }

  /// Closes the file.
  Future<void> close() => _source.close();

  /// The format named for a workbook of Excel 5.0/95.
  static const String biff5Format = '.xls (Excel 5.0/95, BIFF5)';

  /// The text of the STRING record that follows the FORMULA record ending
  /// at [at], past the records that may come between.
  static String? _formulaString(_Records records, int at) {
    var position = at;
    for (var i = 0; i < 4; i++) {
      final record = records.next(position);
      if (record == null) {
        return null;
      }
      if (record.type == _string) {
        return _Strings(records, record, 0).next();
      }
      if (record.type != _shrFmla &&
          record.type != _array &&
          record.type != _table &&
          record.type != _continue) {
        return null;
      }
      position = record.end;
    }
    return null;
  }

  /// Where the sheet starting at each of [positions] must end: where the
  /// next one in the stream starts, or at [end], the stream's. Refuses them
  /// unless each starts past the globals (which end at [globalsEnd]) and
  /// before [end], and no two at the same place: sheets that share their
  /// records would be read again for each. They may be listed in another
  /// order than they lie in.
  static Map<int, int> _sheetEnds(
    List<int> positions,
    int globalsEnd,
    int end,
  ) {
    final sorted = [...positions]..sort();
    final ends = <int, int>{};
    for (var i = 0; i < sorted.length; i++) {
      final position = sorted[i];
      if (position < globalsEnd ||
          position >= end ||
          (i > 0 && sorted[i - 1] == position)) {
        throw XlsFormatException(
          'A sheet starts at $position: not after the workbook globals, '
          'within the stream of $end bytes, apart from the other sheets.',
        );
      }
      ends[position] = i + 1 < sorted.length ? sorted[i + 1] : end;
    }
    return ends;
  }

  /// Whether the sheet whose BOF is at [start] (bounded by [end]) is a
  /// dialog sheet: its WSBOOL record (fDialog), which comes before its
  /// dimensions and cells, says so. Damage is left to [rows] to report.
  static bool _isDialog(_Records records, int start, int end) {
    final bof = records.next(start);
    if (bof == null || bof.type != _bof || bof.end > end) {
      return false;
    }
    var at = bof.end;
    while (true) {
      final record = records.next(at);
      if (record == null ||
          record.end > end ||
          record.type == _eof ||
          record.type == _bof ||
          record.type == _dimensions ||
          record.type == _row ||
          _cellTypes.contains(record.type)) {
        return false;
      }
      if (record.type == _wsBool) {
        return record.length >= 2 &&
            (records.uint16(record.start) & _fDialog) != 0;
      }
      at = record.end;
    }
  }

  static void _need(_Record record, int length) {
    if (record.length < length) {
      throw XlsFormatException(
        'A record (0x${record.type.toRadixString(16)}) is too short.',
      );
    }
  }

  /// The strings of the SST record [record] and its CONTINUE records.
  static List<String> _sharedStrings(_Records records, _Record record) {
    if (record.length < 8) {
      throw const XlsFormatException('The SST record is too short.');
    }
    final unique = records.uint32(record.start + 4);
    if (unique > maxSharedStrings) {
      throw XlsFormatException(
        'The SST record lists $unique strings, more than $maxSharedStrings.',
      );
    }
    final strings = _Strings(records, record, 8);
    final out = [
      for (var i = 0; i < unique && !strings.atEnd; i++) strings.next(),
    ];
    if (out.length < unique) {
      throw XlsFormatException(
        'The SST record holds ${out.length} of its $unique strings.',
      );
    }
    return out;
  }

  /// A ShortXLUnicodeString from [at] to at most [end]: a sheet's name.
  static String _shortString(Uint8List bytes, int at, int end) {
    if (at + 2 > end) {
      return '';
    }
    final count = bytes[at];
    final wide = bytes[at + 1] & 1 != 0;
    final available = (end - at - 2) ~/ (wide ? 2 : 1);
    final length = count < available ? count : available;
    return wide
        ? utf16le(bytes, at + 2, length)
        : latin1Chars(bytes, at + 2, length);
  }

  /// An RK number: 30 bits of an integer or the high 30 bits of a double,
  /// divided by 100 when its lowest bit says so.
  static num _rkValue(int rk) {
    final hundredths = rk & 1 != 0;
    num value;
    if (rk & 2 != 0) {
      // A signed 30-bit integer.
      value = (rk.toSigned(32)) >> 2;
    } else {
      final bits = ByteData(8)..setUint32(4, rk & 0xFFFFFFFC, Endian.little);
      value = bits.getFloat64(0, Endian.little);
    }
    return hundredths ? _whole(value / 100) : _whole(value);
  }

  /// [value] as an `int` when it is whole (as an `.xlsx` stores `5`, not
  /// `5.0`), else as it is.
  static num _whole(num value) {
    if (value is int) {
      return value;
    }
    final number = value.toDouble();
    if (number.isFinite &&
        number == number.truncateToDouble() &&
        number.abs() < 9007199254740992) {
      return number.toInt();
    }
    return number;
  }

  /// The text Excel shows for the error code [code].
  static String _errorText(int code) => switch (code) {
    0x00 => '#NULL!',
    0x07 => '#DIV/0!',
    0x0F => '#VALUE!',
    0x17 => '#REF!',
    0x1D => '#NAME?',
    0x24 => '#NUM!',
    0x2A => '#N/A',
    0x2B => '#GETTING_DATA',
    _ => '#N/A',
  };
}

const int _formula = 0x0006;
const int _eof = 0x000A;
const int _dateMode = 0x0022;
const int _filePass = 0x002F;
const int _continue = 0x003C;
const int _wsBool = 0x0081;
const int _boundSheet = 0x0085;
const int _mulRk = 0x00BD;
const int _mulBlank = 0x00BE;
const int _rString = 0x00D6;
const int _sst = 0x00FC;
const int _labelSst = 0x00FD;
const int _dimensions = 0x0200;
const int _blank = 0x0201;
const int _number = 0x0203;
const int _label = 0x0204;
const int _boolErr = 0x0205;
const int _string = 0x0207;
const int _row = 0x0208;
const int _array = 0x0221;
const int _table = 0x0236;
const int _rk = 0x027E;
const int _shrFmla = 0x04BC;
const int _bof = 0x0809;

/// The columns of a BIFF8 sheet: A to IV.
const int _maxColumns = 256;

/// WSBOOL's flag of a dialog sheet.
const int _fDialog = 0x0010;

/// The records whose first six bytes are a row, a column and a format.
const Set<int> _cellTypes = {
  _formula,
  _mulRk,
  _mulBlank,
  _rString,
  _labelSst,
  _blank,
  _number,
  _label,
  _boolErr,
  _rk,
};

/// A record: its [type] and where its data lies.
typedef _Record = ({int type, int start, int length, int end});

/// The records of a BIFF8 stream.
final class _Records {
  _Records(this.bytes) : data = ByteData.sublistView(bytes);

  final Uint8List bytes;
  final ByteData data;

  /// The record whose header is at [at], or null at the end of the
  /// stream; [XlsFormatException] when its data runs past the end.
  _Record? next(int at) {
    if (at + 4 > bytes.length) {
      return null;
    }
    final type = data.getUint16(at, Endian.little);
    final length = data.getUint16(at + 2, Endian.little);
    if (at + 4 + length > bytes.length) {
      throw XlsFormatException(
        'A record (0x${type.toRadixString(16)}) runs past the end of the '
        'stream.',
      );
    }
    return (type: type, start: at + 4, length: length, end: at + 4 + length);
  }

  /// Where the record after [record] and its CONTINUE records starts.
  /// Nothing is kept for each CONTINUE: a stream may hold millions of
  /// them, four bytes each when empty.
  int endWithContinues(_Record record) {
    var at = record.end;
    while (true) {
      final next = this.next(at);
      if (next == null || next.type != _continue) {
        return at;
      }
      at = next.end;
    }
  }

  int uint16(int at) => data.getUint16(at, Endian.little);

  int uint32(int at) => data.getUint32(at, Endian.little);

  double float64(int at) => data.getFloat64(at, Endian.little);
}

/// Reads XLUnicodeRichExtendedStrings one after the other from the data
/// of a record and of its CONTINUE records (its segments), from [offset]
/// into the record's. Where a string's characters go on in the next
/// segment, that segment starts with a byte of options again, whose
/// lowest bit says whether they go on in two bytes each. Each segment is
/// found when the reading reaches it: nothing is kept for those passed.
final class _Strings {
  _Strings(this._records, _Record record, int offset)
    : _data = _records.bytes,
      _at = record.start + offset,
      _end = record.end;

  final _Records _records;
  final Uint8List _data;

  /// Where the next byte is, and where the segment it is in ends.
  int _at;
  int _end;

  /// Whether the segment that ends at [_end] is the last.
  bool _last = false;

  /// Moves to the next segment, the data of the CONTINUE record at
  /// [_end]; false when no CONTINUE record follows.
  bool _nextSegment() {
    if (_last) {
      return false;
    }
    final next = _records.next(_end);
    if (next == null || next.type != _continue) {
      _last = true;
      return false;
    }
    _at = next.start;
    _end = next.end;
    return true;
  }

  bool get atEnd {
    _skipEmpty();
    return _at >= _end;
  }

  void _skipEmpty() {
    while (_at >= _end && _nextSegment()) {}
  }

  int _byte() {
    _skipEmpty();
    if (_at >= _end) {
      throw const XlsFormatException('A string runs past its record.');
    }
    return _data[_at++];
  }

  int _uint16() => _byte() | _byte() << 8;

  int _uint32() => _uint16() | _uint16() << 16;

  void _skip(int count) {
    for (var left = count; left > 0;) {
      _skipEmpty();
      if (_at >= _end) {
        throw const XlsFormatException('A string runs past its record.');
      }
      final take = left < _end - _at ? left : _end - _at;
      _at += take;
      left -= take;
    }
  }

  /// The next string.
  String next() {
    final count = _uint16();
    final options = _byte();
    var wide = options & 0x01 != 0;
    final runs = options & 0x08 != 0 ? _uint16() : 0;
    final extended = options & 0x04 != 0 ? _uint32() : 0;
    final text = StringBuffer();
    var left = count;
    while (left > 0) {
      if (_at >= _end) {
        // The characters go on in the next segment, after its options.
        if (!_nextSegment()) {
          throw const XlsFormatException('A string runs past its record.');
        }
        if (_at >= _end) {
          throw const XlsFormatException(
            'A string goes on in an empty CONTINUE record.',
          );
        }
        wide = _data[_at++] & 0x01 != 0;
      }
      final size = wide ? 2 : 1;
      final available = (_end - _at) ~/ size;
      final take = left < available ? left : available;
      if (take == 0) {
        throw const XlsFormatException('A string is cut inside a character.');
      }
      text.write(
        wide ? utf16le(_data, _at, take) : latin1Chars(_data, _at, take),
      );
      _at += take * size;
      left -= take;
    }
    _skip(runs * 4 + extended);
    return text.toString();
  }
}
