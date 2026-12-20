import 'cells.dart';

/// The last row a worksheet holds.
const int maxRows = 1048576;

/// A cell border's line, by its SpreadsheetML name.
enum BorderStyle {
  /// A thin line.
  thin,

  /// A medium line.
  medium,

  /// A thick line.
  thick,

  /// A dashed line.
  dashed,

  /// A dotted line.
  dotted,
}

/// Where a cell's content sits across the cell.
enum HorizontalAlignment {
  /// Text to the left, numbers to the right (the default).
  general,

  /// At the left.
  left,

  /// In the middle.
  center,

  /// At the right.
  right,

  /// Stretched to both edges.
  justify,
}

/// Where a cell's content sits down the cell.
enum VerticalAlignment {
  /// At the top.
  top,

  /// In the middle.
  center,

  /// At the bottom (the default).
  bottom,
}

/// How cells look in an XLSX export (`WithStyles`): the parts of
/// PhpSpreadsheet's style array Laravel Excel exports use most. A `null`
/// property is left as it is, so styles that cover the same cell combine.
///
/// Colours are hex, `RRGGBB` or `AARRGGBB`, with or without a leading `#`.
final class CellStyle {
  /// A style; `const CellStyle(bold: true)` is Laravel Excel's
  /// `['font' => ['bold' => true]]`.
  const CellStyle({
    this.bold,
    this.italic,
    this.underline,
    this.fontSize,
    this.fontName,
    this.fontColor,
    this.fill,
    this.border,
    this.borderColor,
    this.horizontal,
    this.vertical,
    this.wrapText,
    this.numberFormat,
  });

  /// Bold text.
  final bool? bold;

  /// Italic text.
  final bool? italic;

  /// Underlined text (a single line).
  final bool? underline;

  /// The font size in points (11 by default).
  final double? fontSize;

  /// The font (Calibri by default), 1 to 31 characters as Excel takes it.
  final String? fontName;

  /// The text colour.
  final String? fontColor;

  /// A solid background colour.
  final String? fill;

  /// A border on all four sides.
  final BorderStyle? border;

  /// The colour of [border] (black by default).
  final String? borderColor;

  /// The horizontal alignment.
  final HorizontalAlignment? horizontal;

  /// The vertical alignment.
  final VerticalAlignment? vertical;

  /// Wraps text onto several lines.
  final bool? wrapText;

  /// A number format code ([NumberFormat]); wins over the column's
  /// `WithColumnFormatting` format.
  final String? numberFormat;

  /// This style with the properties [other] sets put over it.
  CellStyle merge(CellStyle other) => CellStyle(
    bold: other.bold ?? bold,
    italic: other.italic ?? italic,
    underline: other.underline ?? underline,
    fontSize: other.fontSize ?? fontSize,
    fontName: other.fontName ?? fontName,
    fontColor: other.fontColor ?? fontColor,
    fill: other.fill ?? fill,
    border: other.border ?? border,
    borderColor: other.borderColor ?? borderColor,
    horizontal: other.horizontal ?? horizontal,
    vertical: other.vertical ?? vertical,
    wrapText: other.wrapText ?? wrapText,
    numberFormat: other.numberFormat ?? numberFormat,
  );
}

/// A [CellStyle] over the rows and columns of its key; a `null` bound is
/// open (a row key has no columns, a column key no rows).
final class StyleRule {
  /// A rule for rows [firstRow]..[lastRow] and zero-based columns
  /// [firstColumn]..[lastColumn].
  const StyleRule(
    this.style, {
    this.firstRow,
    this.lastRow,
    this.firstColumn,
    this.lastColumn,
  });

  /// The style applied.
  final CellStyle style;

  /// The first row, one-based; `null` for a column key.
  final int? firstRow;

  /// The last row, one-based; `null` for a column key.
  final int? lastRow;

  /// The first column, zero-based; `null` for a row key.
  final int? firstColumn;

  /// The last column, zero-based; `null` for a row key.
  final int? lastColumn;

  /// Whether the rule covers [row].
  bool hasRow(int row) =>
      firstRow == null || (row >= firstRow! && row <= lastRow!);

  /// Whether the rule covers [column].
  bool hasColumn(int column) =>
      firstColumn == null || (column >= firstColumn! && column <= lastColumn!);
}

final RegExp _cell = RegExp(r'^([A-Z]+)([0-9]+)$');
final RegExp _letters = RegExp(r'^[A-Z]+$');
final RegExp _digits = RegExp(r'^[0-9]+$');

/// The rules of [styles], in their order. A key is a row (`1` or `'1'`),
/// rows (`'1:3'`), a column (`'B'`), columns (`'B:D'`), a cell (`'B2'`)
/// or a range (`'A1:C3'`), as Laravel Excel's `styles()` keys; anything
/// else throws a [FormatException], a colour that is not hex too.
List<StyleRule> parseStyles(Map<Object, CellStyle> styles) => [
  for (final MapEntry(:key, :value) in styles.entries)
    _rule(key, _checked(value)),
];

StyleRule _rule(Object key, CellStyle style) {
  if (key is int) {
    final row = _row('$key', key);
    return StyleRule(style, firstRow: row, lastRow: row);
  }
  if (key is! String) {
    throw ArgumentError.value(
      key,
      'key',
      'A style key is a row number or a String',
    );
  }
  final upper = key.toUpperCase();
  final parts = upper.split(':');
  if (parts.length > 2 || parts.any((p) => p.isEmpty)) {
    throw _badKey(key);
  }
  final a = parts.first;
  final b = parts.last;
  if (_digits.hasMatch(a) && _digits.hasMatch(b)) {
    final (first, last) = _order(
      _row(key, int.parse(a)),
      _row(key, int.parse(b)),
    );
    return StyleRule(style, firstRow: first, lastRow: last);
  }
  if (_letters.hasMatch(a) && _letters.hasMatch(b)) {
    final (first, last) = _order(_column(key, a), _column(key, b));
    return StyleRule(style, firstColumn: first, lastColumn: last);
  }
  final (row1, column1) = _cellRef(key, a);
  final (row2, column2) = _cellRef(key, b);
  final (firstRow, lastRow) = _order(row1, row2);
  final (firstColumn, lastColumn) = _order(column1, column2);
  return StyleRule(
    style,
    firstRow: firstRow,
    lastRow: lastRow,
    firstColumn: firstColumn,
    lastColumn: lastColumn,
  );
}

/// The ranges of [merges] as `A1:C3`, normalised; a single cell, a key
/// that is no range, or ranges that overlap throw a [FormatException].
List<String> parseMerges(List<String> merges) {
  final ranges = <(int, int, int, int)>[];
  final out = <String>[];
  for (final merge in merges) {
    final parts = merge.toUpperCase().split(':');
    if (parts.length != 2 ||
        !_cell.hasMatch(parts.first) ||
        !_cell.hasMatch(parts.last)) {
      throw FormatException(
        'Not a range of cells to merge: "$merge" (write it as A1:C1).',
      );
    }
    final (row1, column1) = _cellRef(merge, parts.first);
    final (row2, column2) = _cellRef(merge, parts.last);
    final (top, bottom) = _order(row1, row2);
    final (left, right) = _order(column1, column2);
    if (top == bottom && left == right) {
      throw FormatException(
        'A merge needs two cells or more: "$merge" is one.',
      );
    }
    for (final (t, b, l, r) in ranges) {
      if (top <= b && bottom >= t && left <= r && right >= l) {
        throw FormatException(
          'The merge "$merge" overlaps '
          '${out[ranges.indexOf((t, b, l, r))]}, which a spreadsheet '
          'application refuses.',
        );
      }
    }
    ranges.add((top, bottom, left, right));
    out.add('${columnLetter(left)}$top:${columnLetter(right)}$bottom');
  }
  return out;
}

/// [color] as `AARRGGBB`; throws a [FormatException] when it is not hex.
String argb(String color) {
  final hex = color.startsWith('#') ? color.substring(1) : color;
  if ((hex.length != 6 && hex.length != 8) ||
      !RegExp(r'^[0-9A-Fa-f]+$').hasMatch(hex)) {
    throw FormatException(
      'Not a colour: "$color" (write it as RRGGBB or AARRGGBB).',
    );
  }
  return (hex.length == 6 ? 'FF$hex' : hex).toUpperCase();
}

CellStyle _checked(CellStyle style) {
  for (final color in [style.fontColor, style.fill, style.borderColor]) {
    if (color != null) argb(color);
  }
  final size = style.fontSize;
  if (size != null && !(size > 0 && size <= 409)) {
    throw ArgumentError.value(
      size,
      'fontSize',
      'A font size is above 0 and at most 409 points',
    );
  }
  final name = style.fontName;
  if (name != null && (name.isEmpty || name.length > 31)) {
    throw ArgumentError.value(
      name,
      'fontName',
      'A font name is 1 to 31 characters, as Excel takes it',
    );
  }
  return style;
}

(int, int) _cellRef(String key, String ref) {
  final match = _cell.firstMatch(ref) ?? (throw _badKey(key));
  return (_row(key, int.parse(match[2]!)), _column(key, match[1]!));
}

int _row(String key, int row) {
  if (row < 1 || row > maxRows) {
    throw FormatException('Not a row in "$key": rows run from 1 to $maxRows.');
  }
  return row;
}

int _column(String key, String letters) {
  try {
    return columnIndex(letters);
  } on FormatException catch (e) {
    throw FormatException('Not a column in "$key": ${e.message}');
  }
}

(int, int) _order(int a, int b) => a <= b ? (a, b) : (b, a);

FormatException _badKey(String key) => FormatException(
  'Not a style key: "$key". Use a row (1 or "1:3"), a column ("B" or '
  '"B:D"), a cell ("B2") or a range ("A1:C3").',
);
