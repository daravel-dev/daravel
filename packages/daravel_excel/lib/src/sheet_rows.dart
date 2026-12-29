import 'package:xml/xml_events.dart';

import 'cells.dart';
import 'sparse_cells.dart';
import 'xml_chunks.dart';
import 'zip.dart';

/// A sheet row as read: its 1-based [number] in the sheet and its cells
/// from column A, `null` for empty ones.
final class SheetRow {
  /// Row [number] (from 1) with its [cells].
  const SheetRow(this.number, this.cells);

  /// The row number, from 1.
  final int number;

  /// The cell values, in column order.
  final List<Object?> cells;
}

/// Makes rows of the XML of a sheet, given a chunk at a time.
///
/// Held is what was read since the end of the last tag or comment outside a
/// row; a row lasts from a `<row>` in `<sheetData>` to the `</row>` that matches it, and cells and
/// texts outside a row, or in one within it, are ignored.
final class SheetRows {
  /// The rows of the sheet at [path], whose cells may refer to the [_shared]
  /// strings. Holding more than [maxHeld] bytes is a [ZipFormatException].
  SheetRows(String path, this._shared, {required int maxHeld})
    : _xml = XmlChunks(path, maxHeld: maxHeld),
      _own = OwnElements(path);

  final List<String> _shared;
  final XmlChunks _xml;
  final OwnElements _own;

  /// The bytes of XML held now.
  int get held => _xml.held;

  /// Whether `<sheetData>` is open. Other elements have a `<row>` as well: the
  /// anchor of a form control, for one.
  bool _inData = false;

  /// How many `<row>` are open.
  int _depth = 0;
  int _number = 0;
  final CellsBuilder _cells = CellsBuilder();
  int _column = 0;
  String? _type;
  StringBuffer _value = StringBuffer();
  StringBuffer _inline = StringBuffer();
  bool _inCell = false;
  bool _inValue = false;
  bool _inInlineText = false;
  bool _hasValue = false;

  /// How many `<rPh>` are open: how an inline text is spoken, which is not
  /// part of it.
  int _spoken = 0;

  /// The rows that end in [chunk]. To be iterated to its end before the next
  /// one is added.
  Iterable<SheetRow> add(List<int> chunk) sync* {
    for (final event in _xml.add(chunk)) {
      _xml.pass(event);
      final row = _read(event);
      if (_depth == 0) {
        _xml.release();
      }
      if (row != null) {
        yield row;
      }
    }
    _xml.check();
  }

  /// The rows that end in what is left.
  Iterable<SheetRow> close() sync* {
    for (final event in _xml.close()) {
      if (_read(event) case final row?) {
        yield row;
      }
    }
    // A last row that was cut off is left out. But where rows lie in a row
    // that never ends, all of them would be.
    if (_depth > 1 || _inData && _own.inExtension) {
      throw ZipFormatException('The rows of ${_xml.path} are not closed.');
    }
  }

  /// Reads [event]; the row that it ends, if any.
  SheetRow? _read(XmlEvent event) {
    switch (event) {
      case XmlStartElementEvent(:final isSelfClosing):
        final local = _own.start(event);
        if (local == null) {
          return null;
        }
        if (_depth == 0 && !_inData) {
          _inData = local == 'sheetData' && !isSelfClosing;
        } else if (local == 'row') {
          if (_depth == 0) {
            _number =
                int.tryParse(attributeOf(event, 'r') ?? '') ?? _number + 1;
            if (isSelfClosing) {
              return SheetRow(_number, []);
            }
          }
          if (!isSelfClosing) {
            _depth++;
          }
        } else if (_depth == 1) {
          _startInRow(event, local);
        }
      case XmlEndElementEvent():
        final local = _own.end(event);
        if (local == null) {
          return null;
        }
        if (local == 'row') {
          if (_depth > 0 && --_depth == 0) {
            return _endRow();
          }
        } else if (_depth == 1) {
          _endInRow(local);
        } else if (_depth == 0 && local == 'sheetData') {
          _inData = false;
        }
      case XmlTextEvent(value: final text) || XmlCDATAEvent(value: final text)
          when _depth == 1 && !_own.inExtension:
        if (_inValue) {
          _value.write(text);
        }
        if (_inInlineText) {
          _inline.write(text);
        }
      default:
    }
    return null;
  }

  void _startInRow(XmlStartElementEvent event, String local) {
    switch (local) {
      case 'c':
        final ref = attributeOf(event, 'r');
        _column = ref == null ? _column : _referenceColumn(ref);
        // Cells without `r` count on from the last: past XFD too, a
        // row is longer than a worksheet allows.
        if (_column >= maxColumns) {
          throw const FormatException(
            'A row holds more than the $maxColumns columns a worksheet '
            'allows.',
          );
        }
        _type = attributeOf(event, 't');
        _value = StringBuffer();
        _inline = StringBuffer();
        _hasValue = false;
        _spoken = 0;
        _inCell = !event.isSelfClosing;
        if (event.isSelfClosing) {
          _column++;
        }
      case 'v':
        _inValue = !event.isSelfClosing;
        _hasValue = true;
      case 'rPh' when !event.isSelfClosing:
        _spoken++;
      case 't':
        _inInlineText = !event.isSelfClosing && _spoken == 0;
    }
  }

  void _endInRow(String local) {
    switch (local) {
      case 'v':
        _inValue = false;
      case 'rPh' when _spoken > 0:
        _spoken--;
      case 't':
        _inInlineText = false;
      // Once for each `<c>`: a text is not copied again for a lone `</c>`.
      case 'c' when _inCell:
        _inCell = false;
        final cell = _cellValue();
        if (cell != null) {
          // At its column, as PhpSpreadsheet writes a cell by its
          // coordinate: a reference given twice, or going back, sets
          // that cell again (the last one wins) instead of growing the
          // row, which so never passes maxColumns.
          _cells.put(_column, cell);
        }
        _column++;
    }
  }

  /// The row that has ended. Nothing of it stays here, neither its cells nor
  /// the text of one that was not closed.
  SheetRow _endRow() {
    final row = SheetRow(_number, _cells.take());
    _column = 0;
    _type = null;
    _value = StringBuffer();
    _inline = StringBuffer();
    _inCell = _inValue = _inInlineText = _hasValue = false;
    return row;
  }

  Object? _cellValue() {
    final raw = _value.toString();
    switch (_type) {
      case 's':
        final index = int.tryParse(raw.trim());
        return index != null && index >= 0 && index < _shared.length
            ? _shared[index]
            : null;
      case 'inlineStr':
        return unescapeControls(_inline.toString());
      case 'str' || 'e':
        return raw;
      case 'b':
        return raw.trim() == '1';
      default:
        if (!_hasValue) return null;
        final text = raw.trim();
        return int.tryParse(text) ?? double.tryParse(text) ?? text;
    }
  }

  /// The zero-based column of the cell reference [ref] (`B7` → 1): one
  /// or more letters, then one or more digits, nothing else, as
  /// PhpSpreadsheet's `Coordinate::coordinateFromString` reads it. Any
  /// other shape (`""`, `1A1`, `12A34B5`) is a [FormatException]; it used
  /// to have its digits dropped wherever they were.
  static int _referenceColumn(String ref) {
    var letters = 0;
    while (letters < ref.length && _isLetter(ref.codeUnitAt(letters))) {
      letters++;
    }
    var digits = letters;
    while (digits < ref.length && _isDigit(ref.codeUnitAt(digits))) {
      digits++;
    }
    if (letters == 0 || digits == letters || digits != ref.length) {
      final shown = ref.length <= 16 ? ref : '${ref.substring(0, 16)}…';
      throw FormatException('Not a cell reference: "$shown"');
    }
    return columnIndex(ref.substring(0, letters));
  }

  static bool _isLetter(int c) => (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7a;

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
}

final RegExp _escapedControl = RegExp(
  r'_x005F_(?=x[0-9A-Fa-f]{4}_)|_x00(0[1-8BCEF]|1[0-9A-F])_',
);

/// [text] of a shared or an inline string with the control characters that XML
/// cannot hold, which Excel writes as `_x000B_`. Those that PhpSpreadsheet
/// reads (its `controlCharacterOOXML2PHP`), but for the NUL: PostgreSQL stores
/// none, so `_x0000_` stays text. An underscore that Excel escaped since the
/// text after it reads like an escape (`_x005F_x000B_`) is that underscore.
String unescapeControls(String text) => text.contains('_x00')
    ? text.replaceAllMapped(
        _escapedControl,
        (match) => switch (match[1]) {
          final code? => String.fromCharCode(int.parse(code, radix: 16)),
          null => '_',
        },
      )
    : text;
