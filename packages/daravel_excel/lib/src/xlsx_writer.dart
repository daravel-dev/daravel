import 'cells.dart';
import 'styles.dart';
import 'zip.dart';

const String _main =
    'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String _rel =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
const String _xmlHead =
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n';

/// PhpSpreadsheet's longest cell text; longer text is cut, as it does.
const int maxCellLength = 32767;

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
  final Map<String, int> _cellXfs = {};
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
  }) {
    final rules = parseStyles(styles);
    final ranges = parseMerges(merges);
    if (_sheet != null) {
      endSheet();
    }
    _titles.add(_uniqueTitle(title));
    _sheet = _zip.entry('xl/worksheets/sheet${_titles.length}.xml');
    _row = 0;
    _formats = formats;
    _rules = rules;
    _merges = ranges;
    _cellXfs.clear();
    _columnStyles = {
      for (final MapEntry(:key, :value) in formats.entries)
        key: _xf(CellStyle(numberFormat: value)),
    };
    _buffer
      ..write(_xmlHead)
      ..write('<worksheet xmlns="$_main" xmlns:r="$_rel">');
    _cols(widths);
    _buffer.write('<sheetData>');
  }

  /// Widths and column styles, one `<col>` per run of equal columns.
  void _cols(Map<int, double> widths) {
    final styled = <int, CellStyle>{};
    for (final rule in _rules) {
      if (rule.firstRow != null) continue;
      for (var c = rule.firstColumn!; c <= rule.lastColumn!; c++) {
        styled[c] = (styled[c] ?? const CellStyle()).merge(rule.style);
      }
    }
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
        if (style != null) ' style="${_xf(style)}"',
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
        _cell(i, cells[i], _columnStyles[i] ?? 0, null);
      }
    } else {
      _styledRow(cells);
    }
    _buffer.write('</row>');
    if (_buffer.length > 64 * 1024) {
      _flush();
    }
  }

  /// A row under [_rules]: each cell gets the column's format and the
  /// rules that cover it, in order. A row key covers the cells from A to
  /// the row's last one, a cell or range key its own; the empty cells they
  /// cover are written, styled.
  void _styledRow(List<Object?> cells) {
    var lastCell = cells.length - 1;
    while (lastCell >= 0 && cells[lastCell] == null) {
      lastCell--;
    }
    final rules = [
      for (var r = 0; r < _rules.length; r++)
        if (_rules[r].hasRow(_row)) r,
    ];
    var end = cells.length - 1;
    for (final r in rules) {
      final rule = _rules[r];
      if (rule.firstRow != null) {
        final last = rule.lastColumn ?? lastCell;
        if (last > end) end = last;
      }
    }
    final covering = <int>[];
    for (var i = 0; i <= end; i++) {
      final value = i < cells.length ? cells[i] : null;
      covering.clear();
      var writesEmpty = false;
      for (final r in rules) {
        final rule = _rules[r];
        if (rule.hasColumn(i) && (rule.firstColumn != null || i <= lastCell)) {
          covering.add(r);
          writesEmpty = writesEmpty || rule.firstRow != null;
        }
      }
      if (covering.isEmpty) {
        _cell(i, value, _columnStyles[i] ?? 0, null);
        continue;
      }
      final key = '$i:${covering.join(',')}';
      if (value == null) {
        if (writesEmpty) {
          final style = _cellXfs[key] ??= _xf(_styleOf(i, covering));
          _buffer.write('<c r="${columnLetter(i)}$_row"${_s(style)}/>');
        }
        continue;
      }
      _cell(i, value, _cellXfs[key] ??= _xf(_styleOf(i, covering)), key);
    }
  }

  CellStyle _styleOf(int column, List<int> rules) {
    var style = CellStyle(numberFormat: _formats[column]);
    for (final r in rules) {
      style = style.merge(_rules[r].style);
    }
    return style;
  }

  /// Writes [value] with the cell format [style]; [key] names its rules,
  /// for the date format a date without one gets.
  void _cell(int column, Object? value, int style, String? key) {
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
          style = key == null
              ? _xf(CellStyle(numberFormat: format))
              : _cellXfs['$key:$format'] ??= _xf(
                  (base ?? const CellStyle()).merge(
                    CellStyle(numberFormat: format),
                  ),
                );
        }
        _buffer.write(
          '<c r="$ref"${_s(style)}><v>${_number(ExcelDate.fromDateTime(value))}</v></c>',
        );
      default:
        var text = value is Enum ? value.name : '$value';
        if (text.length > maxCellLength) {
          text = text.substring(0, maxCellLength);
        }
        final space = text != text.trim() ? ' xml:space="preserve"' : '';
        _buffer.write(
          '<c r="$ref"${_s(style)} t="inlineStr"><is><t$space>${escapeXml(text)}</t></is></c>',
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
    if (clean.length > 31) {
      clean = clean.substring(0, 31);
    }
    var candidate = clean;
    for (
      var i = 1;
      _titles.any((t) => t.toLowerCase() == candidate.toLowerCase());
      i++
    ) {
      final suffix = ' $i';
      candidate =
          '${clean.length + suffix.length > 31 ? clean.substring(0, 31 - suffix.length) : clean}$suffix';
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
