import 'cells.dart';
import 'styles.dart';
import 'zip.dart';

const String _main =
    'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String _rel =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String _xmlHead =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';

/// Writes an XLSX workbook one row at a time. Rows go straight into the
/// sheet's deflated ZIP entry; strings are inline (`t="inlineStr"`), so no
/// shared-strings table grows in memory. [take] hands over the bytes
/// written so far.
final class XlsxWriter {
  final ZipStreamWriter _zip = ZipStreamWriter.buffered();
  final List<String> _titles = [];

  /// Cell formats by index (index 0 is the default, no style).
  final List<CellStyle?> _xfs = [null];
  final Map<String, int> _xfOf = {};

  ZipEntrySink? _sheet;
  int _row = 0;
  Map<int, String> _formats = const {};
  Map<int, int> _columnStyles = const {};
  List<StyleRule> _rules = const [];
  List<String> _merges = const [];

  /// The column-only rules (column keys), by index into [_rules].
  List<int> _columnRules = const [];

  /// Cell formats by column: its number format and column-only rules.
  Map<int, int> _columnXfs = const {};

  /// The columns column-only rules style, and their cell formats.
  Map<int, int> _styledColumns = const {};

  /// The row-bound rules (row, cell and range keys) by first row, the next
  /// one to start, those covering the current row, and its [_RowPlan].
  List<int> _rowRules = const [];
  int _nextRowRule = 0;
  final List<int> _active = [];
  _RowPlan? _plan;
  final Map<String, _RowPlan> _plans = {};

  /// Cell formats with a date format added, by cell format and kind.
  final Map<int, int> _dateXfs = {};
  final StringBuffer _buffer = StringBuffer();

  /// Bytes written since the last call.
  List<List<int>> take() {
    _flush();
    return _zip.take();
  }

  /// Starts a sheet named [title] (made valid and unique). [formats] are
  /// number format codes by zero-based column, [widths] column widths,
  /// [styles] cell styles by key and [merges] ranges of merged cells, as
  /// `WithStyles` and `WithMergeCells` take them; a bad key, colour or
  /// range throws before anything is written.
  void startSheet(
    String title, {
    Map<int, String> formats = const {},
    Map<int, double> widths = const {},
    Map<Object, CellStyle> styles = const {},
    List<String> merges = const [],
  }) => _start(
    title,
    formats: formats,
    widths: widths,
    rules: parseStyles(styles),
    merges: parseMerges(merges),
  );

  void _start(
    String title, {
    required Map<int, String> formats,
    required Map<int, double> widths,
    required List<StyleRule> rules,
    required List<String> merges,
  }) {
    if (_sheet != null) {
      endSheet();
    }
    _titles.add(_uniqueTitle(title));
    _sheet = _zip.entry('xl/worksheets/sheet${_titles.length}.xml');
    _row = 0;
    _formats = formats;
    _rules = rules;
    _merges = merges;
    _columnStyles = {
      for (final MapEntry(:key, :value) in formats.entries)
        key: _xf(CellStyle(numberFormat: value)),
    };
    _columnRules = [
      for (var r = 0; r < rules.length; r++)
        if (rules[r].firstRow == null) r,
    ];
    _rowRules = [
      for (var r = 0; r < rules.length; r++)
        if (rules[r].firstRow != null) r,
    ]..sort((a, b) => rules[a].firstRow!.compareTo(rules[b].firstRow!));
    _nextRowRule = 0;
    _active.clear();
    _plan = null;
    _plans.clear();
    final styled = <int, CellStyle>{};
    for (final r in _columnRules) {
      final rule = rules[r];
      for (var c = rule.firstColumn!; c <= rule.lastColumn!; c++) {
        styled[c] = (styled[c] ?? CellStyle(numberFormat: formats[c])).merge(
          rule.style,
        );
      }
    }
    _styledColumns = {
      for (final MapEntry(:key, :value) in styled.entries) key: _xf(value),
    };
    _columnXfs = {..._columnStyles, ..._styledColumns};
    _buffer
      ..write(_xmlHead)
      ..write('<worksheet xmlns="$_main" xmlns:r="$_rel">');
    _cols(widths);
    _buffer.write('<sheetData>');
  }

  /// Widths and column styles (with the column's number format), one
  /// `<col>` per run of equal columns.
  void _cols(Map<int, double> widths) {
    final styled = {
      for (final MapEntry(:key, :value) in _styledColumns.entries)
        if (value != 0) key: value,
    };
    final columns = {...widths.keys, ...styled.keys}.toList()..sort();
    if (columns.isEmpty) {
      return;
    }
    String attributes(int column) {
      final width = widths[column];
      final style = styled[column];
      return [
        if (width != null) ' width="$width" customWidth="1"',
        // Excel's own width for a column given only a style.
        if (width == null) ' width="9.140625"',
        if (style != null) ' style="$style"',
      ].join();
    }

    _buffer.write('<cols>');
    for (var i = 0; i < columns.length;) {
      final first = columns[i];
      final text = attributes(first);
      var last = first;
      while (i + 1 < columns.length &&
          columns[i + 1] == last + 1 &&
          attributes(columns[i + 1]) == text) {
        last = columns[++i];
      }
      i++;
      _buffer.write('<col min="${first + 1}" max="${last + 1}"$text/>');
    }
    _buffer.write('</cols>');
  }

  /// Appends a row: numbers, booleans, dates (as Excel dates), strings;
  /// `null` leaves the cell empty; anything else is written as its text.
  void addRow(List<Object?> cells) {
    if (_sheet == null) {
      startSheet('Worksheet');
    }
    _row++;
    _buffer.write('<row r="$_row">');
    if (_rules.isEmpty) {
      for (var i = 0; i < cells.length; i++) {
        _cell(i, cells[i], _columnStyles[i] ?? 0);
      }
    } else {
      if (_rowRules.isNotEmpty) {
        _advance();
      }
      final plan = _plan;
      if (plan == null) {
        for (var i = 0; i < cells.length; i++) {
          _cell(i, cells[i], _columnXfs[i] ?? 0);
        }
      } else {
        _styledRow(cells, plan);
      }
    }
    _buffer.write('</row>');
    if (_buffer.length > 64 * 1024) {
      _flush();
    }
  }

  /// Moves the row-bound rules covering the row on to [_row]: those that
  /// end before it leave, those that start at it join. The plan changes
  /// only when they do.
  void _advance() {
    var changed = false;
    if (_active.isNotEmpty) {
      final before = _active.length;
      _active.removeWhere((r) => _rules[r].lastRow! < _row);
      changed = _active.length != before;
    }
    while (_nextRowRule < _rowRules.length &&
        _rules[_rowRules[_nextRowRule]].firstRow! <= _row) {
      _active.add(_rowRules[_nextRowRule++]);
      changed = true;
    }
    if (changed) {
      _active.sort();
      _plan = _active.isEmpty
          ? null
          : _plans.putIfAbsent(_active.join(','), () {
              var end = -1;
              for (final r in _active) {
                final last = _rules[r].lastColumn;
                if (last != null && last > end) end = last;
              }
              return _RowPlan(List.of(_active), end);
            });
    }
  }

  /// A row some row-bound rules cover ([plan]): each cell gets the
  /// column's format and the rules that cover it, in their order. A row
  /// key covers the cells from A to the row's last one, a cell or range
  /// key its own; the empty cells they cover are written, styled.
  void _styledRow(List<Object?> cells, _RowPlan plan) {
    var lastCell = cells.length - 1;
    while (lastCell >= 0 && cells[lastCell] == null) {
      lastCell--;
    }
    final end = plan.end > cells.length - 1 ? plan.end : cells.length - 1;
    for (var i = 0; i <= end; i++) {
      final value = i < cells.length ? cells[i] : null;
      final xf = i <= lastCell
          ? plan.inside[i] ??= _coveredXf(plan, i, inside: true)
          : plan.beyond[i] ??= _coveredXf(plan, i, inside: false);
      if (xf < 0) {
        _cell(i, value, _columnXfs[i] ?? 0);
      } else if (value == null) {
        _buffer.write('<c r="${columnLetter(i)}$_row"${_s(xf)}/>');
      } else {
        _cell(i, value, xf);
      }
    }
  }

  /// The cell format of column [column] under [plan], up to the row's last
  /// cell ([inside]) or past it; -1 when no row-bound rule covers it.
  int _coveredXf(_RowPlan plan, int column, {required bool inside}) {
    final covering = [
      for (final r in plan.rules)
        if (_rules[r].hasColumn(column) &&
            (inside || _rules[r].firstColumn != null))
          r,
    ];
    if (covering.isEmpty) {
      return -1;
    }
    final all = [
      ...covering,
      for (final r in _columnRules)
        if (_rules[r].hasColumn(column)) r,
    ]..sort();
    var style = CellStyle(numberFormat: _formats[column]);
    for (final r in all) {
      style = style.merge(_rules[r].style);
    }
    return _xf(style);
  }

  /// Writes [value] with the cell format [style]; a date whose format has
  /// no number format gets a date format added.
  void _cell(int column, Object? value, int style) {
    if (value == null) {
      return;
    }
    final ref = '${columnLetter(column)}$_row';
    switch (value) {
      case bool():
        _buffer.write(
          '<c r="$ref"${_s(style)} t="b"><v>${value ? 1 : 0}</v></c>',
        );
      case num() when value.isFinite:
        _buffer.write('<c r="$ref"${_s(style)}><v>${_number(value)}</v></c>');
      case num():
        return;
      case DateTime():
        final base = _xfs[style];
        if (base?.numberFormat == null) {
          final midnight =
              value.hour == 0 &&
              value.minute == 0 &&
              value.second == 0 &&
              value.millisecond == 0;
          final format = midnight
              ? NumberFormat.dateYyyymmdd
              : NumberFormat.dateDatetime;
          style = _dateXfs[style * 2 + (midnight ? 0 : 1)] ??= _xf(
            (base ?? const CellStyle()).merge(CellStyle(numberFormat: format)),
          );
        }
        _buffer.write(
          '<c r="$ref"${_s(style)}><v>${_number(ExcelDate.fromDateTime(value, date1904: false))}</v></c>',
        );
      default:
        final text = cutText(
          value is Enum ? value.name : '$value',
          maxCellLength,
        );
        final space = text != text.trim() ? ' xml:space="preserve"' : '';
        _buffer.write(
          '<c r="$ref"${_s(style)} t="inlineStr"><is><t$space>${escapeXml(escapeControls(text))}</t></is></c>',
        );
    }
  }

  static String _s(int style) => style == 0 ? '' : ' s="$style"';

  static String _number(num value) {
    if (value is int ||
        value == value.truncateToDouble() && value.abs() < 1e15) {
      return value.toInt().toString();
    }
    return value.toString();
  }

  /// The index of the cell format [style], added the first time.
  int _xf(CellStyle style) {
    final key = _styleKey(style);
    if (key.isEmpty) {
      return 0;
    }
    return _xfOf.putIfAbsent(key, () {
      _xfs.add(style);
      return _xfs.length - 1;
    });
  }

  static String _styleKey(CellStyle s) {
    final parts = [
      _formatKey(s),
      _fontKey(s),
      _fillKey(s),
      _borderKey(s),
      _alignmentKey(s),
    ];
    return parts.every((p) => p.isEmpty) ? '' : parts.join('\u0000');
  }

  static String _formatKey(CellStyle s) => s.numberFormat ?? '';

  static String _fontKey(CellStyle s) =>
      s.bold == true ||
          s.italic == true ||
          s.underline == true ||
          s.fontSize != null ||
          s.fontName != null ||
          s.fontColor != null
      ? _font(s)
      : '';

  static String _fillKey(CellStyle s) => s.fill == null ? '' : _fill(s);

  static String _borderKey(CellStyle s) => s.border == null ? '' : _border(s);

  static String _alignmentKey(CellStyle s) => _alignment(s);

  static String _font(CellStyle s) {
    final name = s.fontName;
    return [
      '<font>',
      if (s.bold == true) '<b/>',
      if (s.italic == true) '<i/>',
      if (s.underline == true) '<u/>',
      '<sz val="${_number(s.fontSize ?? 11)}"/>',
      if (s.fontColor != null) '<color rgb="${argb(s.fontColor!)}"/>',
      if (name == null) '<name val="Calibri"/><family val="2"/>',
      if (name != null) '<name val="${escapeXml(name)}"/>',
      '</font>',
    ].join();
  }

  static String _fill(CellStyle s) =>
      '<fill><patternFill patternType="solid"><fgColor rgb="${argb(s.fill!)}"/>'
      '<bgColor indexed="64"/></patternFill></fill>';

  static String _border(CellStyle s) {
    final color = s.borderColor == null
        ? ''
        : '<color rgb="${argb(s.borderColor!)}"/>';
    final side = 'style="${s.border!.name}">$color';
    return '<border><left $side</left><right $side</right><top $side</top>'
        '<bottom $side</bottom><diagonal/></border>';
  }

  static String _alignment(CellStyle s) {
    final attributes = [
      if (s.horizontal != null) ' horizontal="${s.horizontal!.name}"',
      if (s.vertical != null) ' vertical="${s.vertical!.name}"',
      if (s.wrapText == true) ' wrapText="1"',
    ].join();
    return attributes.isEmpty ? '' : '<alignment$attributes/>';
  }

  /// Finishes the current sheet.
  void endSheet() {
    final sheet = _sheet;
    if (sheet == null) {
      return;
    }
    _buffer.write('</sheetData>');
    if (_merges.isNotEmpty) {
      _buffer.write('<mergeCells count="${_merges.length}">');
      for (final range in _merges) {
        _buffer.write('<mergeCell ref="$range"/>');
      }
      _buffer.write('</mergeCells>');
    }
    _buffer.write('</worksheet>');
    _flush();
    sheet.close();
    _sheet = null;
  }

  void _flush() {
    if (_buffer.isNotEmpty && _sheet != null) {
      _sheet!.addString(_buffer.toString());
      _buffer.clear();
    }
  }

  /// Writes the workbook, its styles and the package parts, then the ZIP
  /// directory.
  void finish() {
    if (_sheet != null) {
      endSheet();
    }
    if (_titles.isEmpty) {
      startSheet('Worksheet');
      endSheet();
    }
    final n = _titles.length;
    _part('[Content_Types].xml', [
      _xmlHead,
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">',
      '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>',
      '<Default Extension="xml" ContentType="application/xml"/>',
      '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>',
      for (var i = 1; i <= n; i++)
        '<Override PartName="/xl/worksheets/sheet$i.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>',
      '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>',
      '</Types>',
    ]);
    _part('_rels/.rels', [
      _xmlHead,
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">',
      '<Relationship Id="rId1" Type="$_rel/officeDocument" Target="xl/workbook.xml"/>',
      '</Relationships>',
    ]);
    _part('xl/workbook.xml', [
      _xmlHead,
      '<workbook xmlns="$_main" xmlns:r="$_rel"><sheets>',
      for (var i = 1; i <= n; i++)
        '<sheet name="${escapeXml(_titles[i - 1])}" sheetId="$i" r:id="rId$i"/>',
      '</sheets></workbook>',
    ]);
    _part('xl/_rels/workbook.xml.rels', [
      _xmlHead,
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">',
      for (var i = 1; i <= n; i++)
        '<Relationship Id="rId$i" Type="$_rel/worksheet" Target="worksheets/sheet$i.xml"/>',
      '<Relationship Id="rId${n + 1}" Type="$_rel/styles" Target="styles.xml"/>',
      '</Relationships>',
    ]);
    _part('xl/styles.xml', _styles());
    _zip.finish();
  }

  List<String> _styles() {
    final custom = <String, int>{};
    int formatId(String code) =>
        _builtinFormats[code] ??
        custom.putIfAbsent(code, () => 164 + custom.length);
    const defaultFont =
        '<font><sz val="11"/><name val="Calibri"/><family val="2"/></font>';
    final fonts = <String, int>{defaultFont: 0};
    final fills = <String, int>{
      '<fill><patternFill patternType="none"/></fill>': 0,
      '<fill><patternFill patternType="gray125"/></fill>': 1,
    };
    final borders = <String, int>{
      '<border><left/><right/><top/><bottom/><diagonal/></border>': 0,
    };
    int id(Map<String, int> list, String xml) =>
        xml.isEmpty ? 0 : list.putIfAbsent(xml, () => list.length);
    final xfs = [
      for (final style in _xfs)
        if (style == null)
          '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
        else
          _xfXml(
            style.numberFormat == null ? 0 : formatId(style.numberFormat!),
            id(fonts, _fontKey(style)),
            id(fills, _fillKey(style)),
            id(borders, _borderKey(style)),
            _alignmentKey(style),
          ),
    ];
    return [
      _xmlHead,
      '<styleSheet xmlns="$_main">',
      if (custom.isNotEmpty) ...[
        '<numFmts count="${custom.length}">',
        for (final MapEntry(:key, :value) in custom.entries)
          '<numFmt numFmtId="$value" formatCode="${escapeXml(key)}"/>',
        '</numFmts>',
      ],
      '<fonts count="${fonts.length}">',
      ...fonts.keys,
      '</fonts>',
      '<fills count="${fills.length}">',
      ...fills.keys,
      '</fills>',
      '<borders count="${borders.length}">',
      ...borders.keys,
      '</borders>',
      '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>',
      '<cellXfs count="${xfs.length}">',
      ...xfs,
      '</cellXfs>',
      '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>',
      '</styleSheet>',
    ];
  }

  static String _xfXml(
    int format,
    int font,
    int fill,
    int border,
    String alignment,
  ) {
    final applied = [
      if (format != 0) ' applyNumberFormat="1"',
      if (font != 0) ' applyFont="1"',
      if (fill != 0) ' applyFill="1"',
      if (border != 0) ' applyBorder="1"',
      if (alignment.isNotEmpty) ' applyAlignment="1"',
    ].join();
    final head =
        '<xf numFmtId="$format" fontId="$font" fillId="$fill" '
        'borderId="$border" xfId="0"$applied';
    return alignment.isEmpty ? '$head/>' : '$head>$alignment</xf>';
  }

  void _part(String name, List<String> content) {
    final entry = _zip.entry(name);
    entry.addString(content.join());
    entry.close();
  }

  String _uniqueTitle(String title) {
    var clean = title.replaceAll(RegExp(r'[\[\]:*?/\\]'), '').trim();
    if (clean.isEmpty) {
      clean = 'Worksheet';
    }
    clean = cutText(clean, 31);
    var candidate = clean;
    for (
      var i = 1;
      _titles.any((t) => t.toLowerCase() == candidate.toLowerCase());
      i++
    ) {
      final suffix = ' $i';
      candidate = '${cutText(clean, 31 - suffix.length)}$suffix';
    }
    return candidate;
  }

  static const Map<String, int> _builtinFormats = {
    'General': 0,
    '0': 1,
    '0.00': 2,
    '#,##0': 3,
    '#,##0.00': 4,
    '0%': 9,
    '0.00%': 10,
    '@': 49,
  };
}

final RegExp _toEscape = RegExp('[\x00-\x08\x0B\x0C\x0E-\x1F]|_x');
final RegExp _nowhere = RegExp('[\x00\uFFFE\uFFFF]');
final RegExp _control = RegExp('[\x01-\x08\x0B\x0C\x0E-\x1F]');
final RegExp _likeEscape = RegExp(
  '_(?=x[0-9A-Fa-f]{4}[_\x01-\x08\x0B\x0C\x0E-\x1F])',
);

/// The [text] of a cell with the control characters that XML cannot hold as
/// Excel and PhpSpreadsheet write them, `_x0001_`, and with `_x005F_` for the
/// underscore of a text that reads like such an escape, as Excel does:
/// `unescapeControls` gives the text back. A NUL is left out, as nothing
/// reads it.
String escapeControls(String text) => text.contains(_toEscape)
    ? text
          .replaceAll(_nowhere, '')
          .replaceAll(_likeEscape, '_x005F_')
          .replaceAllMapped(
            _control,
            (match) =>
                '_x${match[0]!.codeUnitAt(0).toRadixString(16).toUpperCase().padLeft(4, '0')}_',
          )
    : text;

/// [text] escaped for XML content and attributes, without the control
/// characters XML 1.0 forbids (they would make the file unreadable).
String escapeXml(String text) {
  final buffer = StringBuffer();
  for (final unit in text.codeUnits) {
    switch (unit) {
      case 0x26:
        buffer.write('&amp;');
      case 0x3C:
        buffer.write('&lt;');
      case 0x3E:
        buffer.write('&gt;');
      case 0x22:
        buffer.write('&quot;');
      case 0x09 || 0x0A || 0x0D:
        buffer.writeCharCode(unit);
      case < 0x20 || 0xFFFE || 0xFFFF:
        break;
      default:
        buffer.writeCharCode(unit);
    }
  }
  return buffer.toString();
}

/// The cell formats of the rows one set of row-bound rules covers, by
/// column, filled as the columns are met: [inside] up to a row's last cell,
/// [beyond] past it (where row keys stop). -1 is a column no rule covers.
final class _RowPlan {
  _RowPlan(this.rules, this.end);

  /// The rules, by index, in their order.
  final List<int> rules;

  /// The last column a cell or range rule covers; -1 for none.
  final int end;

  final Map<int, int> inside = {};
  final Map<int, int> beyond = {};
}

/// Starts a sheet of [writer] with rules and merges already parsed (by
/// `parseStyles` and `parseMerges`), as `XlsxWriter.startSheet`.
void startParsedSheet(
  XlsxWriter writer,
  String title, {
  Map<int, String> formats = const {},
  Map<int, double> widths = const {},
  List<StyleRule> rules = const [],
  List<String> merges = const [],
}) => writer._start(
  title,
  formats: formats,
  widths: widths,
  rules: rules,
  merges: merges,
);
