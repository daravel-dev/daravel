import 'dart:convert';

import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/exporter.dart';
import 'package:daravel_excel/src/zip.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

/// An export with optional styles, merges, widths and formats.
final class StyledExport
    implements
        FromCollection,
        WithStyles,
        WithMergeCells,
        WithColumnWidths,
        WithColumnFormatting,
        WithTitle {
  StyledExport(
    this.rows, {
    this.cellStyles = const {},
    this.merges = const [],
    this.widths = const {},
    this.formats = const {},
    this.name = 'Worksheet',
  });

  final List<Object?> rows;
  final Map<Object, CellStyle> cellStyles;
  final List<String> merges;
  final Map<String, double> widths;
  final Map<String, String> formats;
  final String name;

  @override
  List<Object?> collection() => rows;

  @override
  Map<Object, CellStyle> styles() => cellStyles;

  @override
  List<String> mergeCells() => merges;

  @override
  Map<String, double> columnWidths() => widths;

  @override
  Map<String, String> columnFormats() => formats;

  @override
  String title() => name;
}

final class TwoStyledSheets implements WithMultipleSheets {
  TwoStyledSheets(this.first, this.second);
  final Object first;
  final Object second;

  @override
  List<Object> sheets() => [first, second];
}

/// The style of one cell, resolved through `cellXfs` to its font, fill,
/// border and alignment, as a spreadsheet application reads it.
typedef Resolved = ({
  bool bold,
  bool italic,
  bool underline,
  String size,
  String font,
  String? color,
  String? fill,
  Map<String, (String, String?)> border,
  String? horizontal,
  String? vertical,
  bool wrap,
  String format,
});

/// A minimal reader of the parts this package writes, strict about the
/// structure a spreadsheet application checks: counts that match their
/// children, style indexes in range, the schema's element order.
final class Book {
  Book._(this.parts);

  final Map<String, XmlDocument> parts;

  static Future<Book> read(List<int> bytes) async {
    final zip = await ZipReader.open(RandomAccessSource.bytes(bytes));
    final parts = <String, XmlDocument>{};
    for (final name in zip.entries.keys) {
      if (name.endsWith('.xml') || name.endsWith('.rels')) {
        parts[name] = XmlDocument.parse(
          await utf8.decodeStream(zip.read(name)),
        );
      }
    }
    await zip.close();
    final book = Book._(parts);
    book._checkStyles();
    return book;
  }

  XmlElement get _styles => parts['xl/styles.xml']!.rootElement;

  XmlElement sheet([int n = 1]) =>
      parts['xl/worksheets/sheet$n.xml']!.rootElement;

  List<XmlElement> _list(String name) {
    final list = _styles.getElement(name);
    if (list == null) return const [];
    final children = list.childElements.toList();
    expect(list.getAttribute('count'), '${children.length}', reason: name);
    return children;
  }

  void _checkStyles() {
    expect(
      [for (final e in _styles.childElements) e.localName],
      orderedEquals(
        [
          'numFmts',
          'fonts',
          'fills',
          'borders',
          'cellStyleXfs',
          'cellXfs',
          'cellStyles',
        ].where((n) => _styles.getElement(n) != null),
      ),
    );
    final fonts = _list('fonts').length;
    final fills = _list('fills').length;
    final borders = _list('borders').length;
    final formats = {
      for (final f in _list('numFmts')) f.getAttribute('numFmtId')!,
    };
    for (final xf in _list('cellXfs')) {
      expect(int.parse(xf.getAttribute('fontId')!), lessThan(fonts));
      expect(int.parse(xf.getAttribute('fillId')!), lessThan(fills));
      expect(int.parse(xf.getAttribute('borderId')!), lessThan(borders));
      final id = int.parse(xf.getAttribute('numFmtId')!);
      expect(id < 164 || formats.contains('$id'), isTrue);
    }
    for (final border in _list('borders')) {
      expect(
        [for (final e in border.childElements) e.localName],
        ['left', 'right', 'top', 'bottom', 'diagonal'],
      );
    }
    final xfs = _list('cellXfs').length;
    for (final name in parts.keys.where((n) => n.contains('worksheets/'))) {
      final root = parts[name]!.rootElement;
      for (final element in root.descendantElements) {
        final s = element.getAttribute('s') ?? element.getAttribute('style');
        if (s != null &&
            (element.localName == 'c' || element.localName == 'col')) {
          expect(
            int.parse(s),
            lessThan(xfs),
            reason: '$name ${element.toXmlString()}',
          );
        }
      }
      // CT_Worksheet's sequence, for the parts written here.
      const order = [
        'sheetPr',
        'dimension',
        'sheetViews',
        'sheetFormatPr',
        'cols',
        'sheetData',
        'mergeCells',
      ];
      final names = [for (final e in root.childElements) e.localName];
      expect(names, orderedEquals(order.where(names.contains)));
      final merges = root.getElement('mergeCells');
      if (merges != null) {
        expect(merges.getAttribute('count'), '${merges.childElements.length}');
      }
    }
  }

  XmlElement? cell(String ref, [int n = 1]) =>
      sheet(n)
          .findAllElements('c')
          .where((c) => c.getAttribute('r') == ref)
          .firstOrNull;

  int xfOf(String ref, [int n = 1]) =>
      int.parse(cell(ref, n)?.getAttribute('s') ?? '0');

  int get xfCount => _list('cellXfs').length;

  Resolved style(String ref, [int n = 1]) => resolve(xfOf(ref, n));

  Resolved resolve(int index) {
    final xf = _list('cellXfs')[index];
    final font = _list('fonts')[int.parse(xf.getAttribute('fontId')!)];
    final fill = _list('fills')[int.parse(xf.getAttribute('fillId')!)];
    final border = _list('borders')[int.parse(xf.getAttribute('borderId')!)];
    final alignment = xf.getElement('alignment');
    final formatId = xf.getAttribute('numFmtId')!;
    final custom = {
      for (final f in _list('numFmts'))
        f.getAttribute('numFmtId')!: f.getAttribute('formatCode')!,
    };
    final pattern = fill.getElement('patternFill');
    return (
      bold: font.getElement('b') != null,
      italic: font.getElement('i') != null,
      underline: font.getElement('u') != null,
      size: font.getElement('sz')!.getAttribute('val')!,
      font: font.getElement('name')!.getAttribute('val')!,
      color: font.getElement('color')?.getAttribute('rgb'),
      fill: pattern?.getAttribute('patternType') == 'solid'
          ? pattern!.getElement('fgColor')!.getAttribute('rgb')
          : null,
      border: {
        for (final side in border.childElements)
          if (side.getAttribute('style') != null)
            side.localName: (
              side.getAttribute('style')!,
              side.getElement('color')?.getAttribute('rgb'),
            ),
      },
      horizontal: alignment?.getAttribute('horizontal'),
      vertical: alignment?.getAttribute('vertical'),
      wrap: alignment?.getAttribute('wrapText') == '1',
      format: custom[formatId] ?? 'builtin:$formatId',
    );
  }

  String xml(String part) => parts[part]!.toXmlString();

  int count(String list) => _list(list).length;

  List<String?> fills() => [
    for (final fill in _list('fills'))
      fill.getElement('patternFill')!.getAttribute('patternType'),
  ];

  Map<String, String> formatIds() => {
    for (final f in _list('numFmts'))
      f.getAttribute('numFmtId')!: f.getAttribute('formatCode')!,
  };

  /// The children of the font of a cell's style [_] (resolved again from
  /// the cell A1 of sheet 1).
  List<String> fontChildren(Resolved _) {
    final xf = _list('cellXfs')[xfOf('A1')];
    final font = _list('fonts')[int.parse(xf.getAttribute('fontId')!)];
    return [for (final e in font.childElements) e.localName];
  }

  List<Map<String, String>> cols([int n = 1]) => [
    for (final col in sheet(n).findAllElements('col'))
      {for (final a in col.attributes) a.localName: a.value},
  ];

  List<String> merges([int n = 1]) => [
    for (final m in sheet(n).findAllElements('mergeCell'))
      m.getAttribute('ref')!,
  ];
}

Future<Book> book(Object export) async =>
    Book.read(await Excel.raw(export, ExcelType.xlsx));

void main() {
  group('WithStyles', () {
    test(
      'a row key styles that row from A to its last cell, empty ones too',
      () async {
        final b = await book(
          StyledExport(
            [
              ['Name', null, 'Score', null],
              ['Ana', 'x', 90, 'extra'],
            ],
            cellStyles: {1: const CellStyle(bold: true)},
          ),
        );
        expect(b.style('A1').bold, isTrue);
        expect(b.cell('B1'), isNotNull, reason: 'the empty cell is styled');
        expect(b.style('B1').bold, isTrue);
        expect(b.style('C1').bold, isTrue);
        expect(b.cell('D1'), isNull, reason: 'past the last cell of row 1');
        expect(b.style('A2').bold, isFalse);
        expect(b.style('D2').bold, isFalse);
      },
    );

    test('string row keys and row ranges, as "1" and "2:3"', () async {
      final b = await book(
        StyledExport(
          [
            ['a'],
            ['b'],
            ['c'],
            ['d'],
          ],
          cellStyles: {
            '1': const CellStyle(italic: true),
            '2:3': const CellStyle(underline: true),
          },
        ),
      );
      expect(b.style('A1').italic, isTrue);
      expect(b.style('A2').underline, isTrue);
      expect(b.style('A3').underline, isTrue);
      expect(b.style('A4').underline, isFalse);
    });

    test(
      'a column key styles its cells and the column for new cells',
      () async {
        final b = await book(
          StyledExport(
            [
              ['a', 'b', 'c'],
              ['d', null, 'f'],
            ],
            cellStyles: {
              'B': const CellStyle(fill: 'FFFF00'),
              'd:e': const CellStyle(italic: true),
            },
          ),
        );
        expect(b.style('B1').fill, 'FFFFFF00');
        expect(b.cell('B2'), isNull, reason: 'the column style covers it');
        expect(b.style('A1').fill, isNull);
        final cols = b.cols();
        expect(cols, hasLength(2));
        expect(cols[0], containsPair('min', '2'));
        expect(cols[0], containsPair('max', '2'));
        expect(b.resolve(int.parse(cols[0]['style']!)).fill, 'FFFFFF00');
        expect(cols[0], containsPair('width', '9.140625'));
        expect(cols[0].containsKey('customWidth'), isFalse);
        expect(cols[1], containsPair('min', '4'));
        expect(cols[1], containsPair('max', '5'));
        expect(b.resolve(int.parse(cols[1]['style']!)).italic, isTrue);
      },
    );

    test('cell and range keys, empty cells in the range included', () async {
      final b = await book(
        StyledExport(
          [
            ['a', 'b'],
            ['c', 'd'],
            ['e', 'f'],
          ],
          cellStyles: {
            'B1': const CellStyle(bold: true),
            'a2:d3': const CellStyle(fill: '#00ff00'),
          },
        ),
      );
      expect(b.style('B1').bold, isTrue);
      expect(b.style('A1').bold, isFalse);
      for (final ref in ['A2', 'B2', 'C2', 'D2', 'A3', 'D3']) {
        expect(b.style(ref).fill, 'FF00FF00', reason: ref);
      }
      expect(b.cell('C2')!.children, isEmpty, reason: 'styled, no value');
      expect(b.cell('C1'), isNull);
    });

    test('a range backwards is the same range', () async {
      final b = await book(
        StyledExport(
          [
            ['a', 'b'],
            ['c', 'd'],
          ],
          cellStyles: {'B2:A1': const CellStyle(italic: true)},
        ),
      );
      expect(b.style('A1').italic, isTrue);
      expect(b.style('B2').italic, isTrue);
    });

    test('keys apply in order, later properties winning', () async {
      final b = await book(
        StyledExport(
          [
            ['a', 'b'],
          ],
          cellStyles: {
            1: const CellStyle(bold: true, fontSize: 14),
            'A1': const CellStyle(fontSize: 18, bold: false),
          },
        ),
      );
      expect(b.style('A1').size, '18');
      expect(b.style('A1').bold, isFalse);
      expect(b.style('B1').size, '14');
      expect(b.style('B1').bold, isTrue);
    });

    test('font, fill, borders and alignment reach the cell', () async {
      final b = await book(
        StyledExport(
          [
            ['a'],
          ],
          cellStyles: {
            'A1': const CellStyle(
              bold: true,
              italic: true,
              underline: true,
              fontSize: 12.5,
              fontName: 'Arial',
              fontColor: '80123ABC',
              fill: 'ddeeff',
              border: BorderStyle.thin,
              borderColor: '000000',
              horizontal: HorizontalAlignment.center,
              vertical: VerticalAlignment.top,
              wrapText: true,
            ),
          },
        ),
      );
      final s = b.style('A1');
      expect(s.bold && s.italic && s.underline, isTrue);
      expect(s.size, '12.5');
      expect(s.font, 'Arial');
      expect(s.color, '80123ABC');
      expect(s.fill, 'FFDDEEFF');
      expect(s.border, {
        for (final side in ['left', 'right', 'top', 'bottom'])
          side: ('thin', 'FF000000'),
      });
      expect(s.horizontal, 'center');
      expect(s.vertical, 'top');
      expect(s.wrap, isTrue);
    });

    test('every border style is written by its schema name', () async {
      for (final style in BorderStyle.values) {
        final b = await book(
          StyledExport(
            [
              ['a'],
            ],
            cellStyles: {'A1': CellStyle(border: style)},
          ),
        );
        expect(b.style('A1').border['left'], (style.name, null));
      }
    });

    test(
      'a style keeps the column number format; its own format wins',
      () async {
        final b = await book(
          StyledExport(
            [
              ['Price', 'Total'],
              [1.5, 2.5],
            ],
            formats: {'A:B': NumberFormat.number00},
            cellStyles: {
              1: const CellStyle(bold: true),
              'B2': const CellStyle(numberFormat: '#,##0'),
            },
          ),
        );
        expect(b.style('A1').bold, isTrue);
        expect(b.style('A1').format, 'builtin:2');
        expect(b.style('A2').format, 'builtin:2');
        expect(b.style('B2').format, 'builtin:3');
      },
    );

    test('a styled date still gets a date format', () async {
      final b = await book(
        StyledExport(
          [
            [DateTime.utc(2026, 1, 2)],
          ],
          cellStyles: {1: const CellStyle(bold: true)},
        ),
      );
      expect(b.style('A1').bold, isTrue);
      expect(b.style('A1').format, 'yyyy-mm-dd');
    });

    test('dates and date-times in one styled column', () async {
      final b = await book(
        StyledExport(
          [
            [DateTime.utc(2026, 1, 2)],
            [DateTime.utc(2026, 1, 2, 7, 30)],
            [DateTime.utc(2026, 1, 3)],
          ],
          cellStyles: {'A': const CellStyle(bold: true)},
        ),
      );
      expect(b.style('A1').format, 'yyyy-mm-dd');
      expect(b.style('A2').format, isNot('yyyy-mm-dd'));
      expect(b.style('A2').format, contains('hh:mm'));
      expect(b.style('A3').format, 'yyyy-mm-dd');
      for (final ref in ['A1', 'A2', 'A3']) {
        expect(b.style(ref).bold, isTrue, reason: ref);
      }
    });

    test('equal styles share one cell format', () async {
      final b = await book(
        StyledExport(
          [
            for (var i = 0; i < 1200; i++) ['n$i', i],
          ],
          cellStyles: {
            'A': const CellStyle(bold: true),
            'B': const CellStyle(bold: true),
          },
        ),
      );
      expect(b.xfCount, 2);
      expect(b.xfOf('A1'), b.xfOf('B1200'));
    });

    test('widths and column styles share one <col>, spans joined', () async {
      final b = await book(
        StyledExport(
          [
            ['a', 'b', 'c', 'd', 'e'],
          ],
          widths: {'B': 20, 'E': 8},
          cellStyles: {'B:D': const CellStyle(italic: true)},
        ),
      );
      final cols = b.cols();
      expect(cols, hasLength(3));
      expect(cols[0], containsPair('min', '2'));
      expect(cols[0], containsPair('max', '2'));
      expect(cols[0], containsPair('width', '20.0'));
      expect(cols[0], containsPair('customWidth', '1'));
      expect(cols[0]['style'], isNotNull);
      expect(cols[1], containsPair('min', '3'));
      expect(cols[1], containsPair('max', '4'));
      expect(cols[1], containsPair('style', cols[0]['style']));
      expect(cols[2], containsPair('min', '5'));
      expect(cols[2], containsPair('width', '8.0'));
      expect(cols[2].containsKey('style'), isFalse);
    });

    test('each sheet has its own styles in one stylesheet', () async {
      final b = await book(
        TwoStyledSheets(
          StyledExport(
            [
              ['a'],
            ],
            cellStyles: {'A1': const CellStyle(bold: true)},
            name: 'One',
          ),
          StyledExport(
            [
              ['b'],
            ],
            cellStyles: {'A1': const CellStyle(italic: true)},
            merges: ['A1:B1'],
            name: 'Two',
          ),
        ),
      );
      expect(b.style('A1').bold, isTrue);
      expect(b.style('A1').italic, isFalse);
      expect(b.style('A1', 2).italic, isTrue);
      expect(b.style('A1', 2).bold, isFalse);
      expect(b.merges(), isEmpty);
      expect(b.merges(2), ['A1:B1']);
    });

    test('a font name and a number format are escaped', () async {
      final b = await book(
        StyledExport(
          [
            [1.5],
          ],
          cellStyles: {
            'A1': const CellStyle(fontName: 'A"&<B', numberFormat: '0.00" kg"'),
          },
        ),
      );
      expect(b.style('A1').font, 'A"&<B');
      expect(b.style('A1').format, '0.00" kg"');
      expect(
        b.xml('xl/styles.xml'),
        contains('<name val="A&quot;&amp;&lt;B"/>'),
      );
    });

    test('custom number formats are numbered from 164', () async {
      final b = await book(
        StyledExport(
          [
            [1, 2, 3],
          ],
          cellStyles: {
            'A1': const CellStyle(numberFormat: '0.000'),
            'B1': const CellStyle(numberFormat: '#,##0'),
            'C1': const CellStyle(numberFormat: '0.0000'),
          },
        ),
      );
      expect(b.formatIds(), {'164': '0.000', '165': '0.0000'});
      expect(b.style('B1').format, 'builtin:3');
    });

    test('a styled boolean keeps its type', () async {
      final b = await book(
        StyledExport(
          [
            [true],
          ],
          cellStyles: {1: const CellStyle(bold: true)},
        ),
      );
      expect(b.cell('A1')!.getAttribute('t'), 'b');
      expect(b.cell('A1')!.getElement('v')!.innerText, '1');
      expect(b.style('A1').bold, isTrue);
    });

    test('fonts, fills and borders are shared each on its own', () async {
      final b = await book(
        StyledExport(
          [
            ['a', 'b', 'c', 'd'],
          ],
          cellStyles: {
            'A1': const CellStyle(bold: true, fill: 'FF0000'),
            'B1': const CellStyle(bold: true, fill: '0000FF'),
            'C1': const CellStyle(bold: true, border: BorderStyle.thin),
            'D1': const CellStyle(
              italic: true,
              fill: 'FF0000',
              border: BorderStyle.thin,
            ),
          },
        ),
      );
      expect(b.count('fonts'), 3);
      expect(b.count('fills'), 4);
      expect(b.count('borders'), 2);
      expect(b.xfCount, 5);
      expect(b.fills().take(2), ['none', 'gray125']);
    });

    test('a font\'s children in the order Excel writes them', () async {
      final b = await book(
        StyledExport(
          [
            ['a'],
          ],
          cellStyles: {
            'A1': const CellStyle(
              underline: true,
              fontColor: '112233',
              italic: true,
              bold: true,
              fontSize: 9,
            ),
          },
        ),
      );
      expect(b.fontChildren(b.style('A1')), [
        'b',
        'i',
        'u',
        'sz',
        'color',
        'name',
        'family',
      ]);
    });

    test('rows below the last one written are not styled', () async {
      final b = await book(
        StyledExport(
          [
            ['a'],
            ['b'],
          ],
          cellStyles: {'A1:B5': const CellStyle(fill: 'EEEEEE')},
          merges: ['A4:B5'],
        ),
      );
      expect(b.style('B2').fill, 'FFEEEEEE');
      expect(b.sheet().findAllElements('row'), hasLength(2));
      expect(b.cell('A3'), isNull);
      expect(b.merges(), ['A4:B5']);
    });

    test('a column style holds the column format; no style 0', () async {
      final b = await book(
        StyledExport(
          [
            [1, 2],
          ],
          formats: {'A': NumberFormat.number00},
          cellStyles: {
            'A': const CellStyle(bold: true),
            'B': const CellStyle(bold: false),
          },
        ),
      );
      final cols = b.cols();
      final a = cols.singleWhere((c) => c['min'] == '1');
      expect(b.resolve(int.parse(a['style']!)).format, 'builtin:2');
      expect(b.resolve(int.parse(a['style']!)).bold, isTrue);
      expect(cols.every((c) => c['style'] != '0'), isTrue);
    });

    test('row-bound rules come and go as the rows pass', () async {
      final b = await book(
        StyledExport(
          [
            for (var i = 0; i < 12; i++) ['r$i', i],
          ],
          cellStyles: {
            'B': const CellStyle(bold: true, italic: true),
            '6:7': const CellStyle(italic: false, fontColor: '00FF00'),
            '2:3': const CellStyle(underline: true),
            'A9:C9': const CellStyle(fill: 'ABCDEF'),
            1: const CellStyle(fontSize: 14),
          },
        ),
      );
      for (var row = 1; row <= 12; row++) {
        final a = b.style('A$row');
        final bb = b.style('B$row');
        expect(a.size, row == 1 ? '14' : '11', reason: 'A$row');
        expect(a.underline, row == 2 || row == 3, reason: 'A$row');
        expect(a.color, row == 6 || row == 7 ? 'FF00FF00' : null);
        expect(a.fill, row == 9 ? 'FFABCDEF' : null, reason: 'A$row');
        expect(a.bold, isFalse, reason: 'A$row');
        expect(bb.bold, isTrue, reason: 'B$row');
        // '6:7' comes after 'B', so its italic: false wins there.
        expect(bb.italic, row != 6 && row != 7, reason: 'B$row');
      }
      expect(b.cell('C9'), isNotNull);
      expect(b.cell('C8'), isNull);
    });

    test('without styles the parts are as before', () async {
      final b = await book(
        StyledExport([
          ['a', 1],
        ]),
      );
      expect(b.sheet().getElement('cols'), isNull);
      expect(b.sheet().getElement('mergeCells'), isNull);
      expect(b.xfCount, 1);
      expect(b.cell('A1')!.getAttribute('s'), isNull);
    });

    test('the values read back unchanged', () async {
      final bytes = await Excel.raw(
        StyledExport(
          [
            ['Name', 'Score'],
            ['Ana', 90],
          ],
          cellStyles: {
            1: const CellStyle(bold: true),
            'A1:C2': const CellStyle(fill: 'EEEEEE'),
          },
          merges: ['A3:B3'],
        ),
        ExcelType.xlsx,
      );
      final rows = await Excel.toArray(bytes, type: ExcelType.xlsx);
      final sheet = rows.single;
      expect(sheet[0]['0'], 'Name');
      expect(sheet[0]['1'], 'Score');
      expect(sheet[1]['0'], 'Ana');
      expect(sheet[1]['1'], 90);
      // The styled empty cell C1 reads as empty.
      expect(sheet[0]['2'], isNull);
    });

    test('CSV ignores styles and merges', () async {
      final bytes = await Excel.raw(
        StyledExport(
          [
            ['a', 'b'],
          ],
          cellStyles: {1: const CellStyle(bold: true)},
          merges: ['A1:B1'],
        ),
        ExcelType.csv,
      );
      expect(utf8.decode(bytes), '"a","b"\n');
    });
  });

  group('WithMergeCells', () {
    test('merges are written after the rows, normalised', () async {
      final b = await book(
        StyledExport(
          [
            ['Title'],
            ['a', 'b'],
          ],
          merges: ['A1:C1', 'b4:a3'],
        ),
      );
      expect(b.merges(), ['A1:C1', 'A3:B4']);
      final names = [for (final e in b.sheet().childElements) e.localName];
      expect(names, ['sheetData', 'mergeCells']);
    });
  });

  group('refused before any byte', () {
    Future<void> refused(Object export, Matcher matcher) async {
      await expectLater(Excel.raw(export, ExcelType.xlsx), throwsA(matcher));
    }

    StyledExport keyed(Object key) => StyledExport(
      [
        ['a'],
      ],
      cellStyles: {key: const CellStyle(bold: true)},
    );

    test('a key that is no row, column, cell or range', () async {
      for (final key in [
        'A0',
        '0',
        0,
        'B2:',
        ':',
        '',
        'A1:B',
        '1:B',
        'XFE1',
        'A1048577',
        '1048577',
        'A1:B2:C3',
        ' A1',
      ]) {
        await refused(
          keyed(key),
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('$key'),
          ),
        );
      }
      await refused(keyed(1.5), isA<ArgumentError>());
    });

    test('a colour that is not RRGGBB or AARRGGBB', () async {
      for (final color in ['red', 'FFF', '12345G', '#1234567']) {
        await refused(
          StyledExport(
            [
              ['a'],
            ],
            cellStyles: {'A1': CellStyle(fill: color)},
          ),
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains(color),
          ),
        );
        await refused(
          StyledExport(
            [
              ['a'],
            ],
            cellStyles: {'A1': CellStyle(fontColor: color)},
          ),
          isA<FormatException>(),
        );
        await refused(
          StyledExport(
            [
              ['a'],
            ],
            cellStyles: {
              'A1': CellStyle(borderColor: color, border: BorderStyle.thin),
            },
          ),
          isA<FormatException>(),
        );
      }
    });

    test('a font size that is not positive', () async {
      await refused(
        StyledExport(
          [
            ['a'],
          ],
          cellStyles: {'A1': const CellStyle(fontSize: 0)},
        ),
        isA<ArgumentError>(),
      );
    });

    test('a font name that is empty or longer than 31 characters', () async {
      for (final name in ['', 'F' * 32]) {
        await refused(
          StyledExport(
            [
              ['a'],
            ],
            cellStyles: {'A1': CellStyle(fontName: name)},
          ),
          isA<ArgumentError>(),
        );
      }
      final b = await book(
        StyledExport(
          [
            ['a'],
          ],
          cellStyles: {'A1': CellStyle(fontName: 'F' * 31)},
        ),
      );
      expect(b.style('A1').font, 'F' * 31);
    });

    test('a merge of one cell, a bad range, or overlapping merges', () async {
      for (final merges in [
        ['A1'],
        ['A1:A1'],
        ['A1:'],
        ['1:2'],
        ['A:B'],
        ['A1:B2', 'B2:C3'],
        ['A1:C3', 'b2:b2'],
      ]) {
        await refused(
          StyledExport([
            ['a'],
          ], merges: merges),
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('"${merges.last}"'),
          ),
        );
      }
      // Touching is not overlapping.
      final b = await book(
        StyledExport(
          [
            ['a'],
          ],
          merges: ['A1:B2', 'C1:D2', 'A3:D3'],
        ),
      );
      expect(b.merges(), hasLength(3));
    });

    test(
      'a bad second sheet fails before the first sheet is written',
      () async {
        for (final bad in [
          keyed('A0'),
          StyledExport(
            [
              ['a'],
            ],
            cellStyles: {'A1': const CellStyle(fill: 'red')},
          ),
          StyledExport(
            [
              ['a'],
            ],
            merges: ['A1:B2', 'B2:C3'],
          ),
        ]) {
          final events = <Object>[];
          await exportStream(
            TwoStyledSheets(
              StyledExport([
                ['fine'],
              ]),
              bad,
            ),
            ExcelType.xlsx,
          ).handleError(events.add).forEach(events.add);
          expect(events, hasLength(1));
          expect(
            events.single,
            anyOf(isA<FormatException>(), isA<ArgumentError>()),
          );
        }
      },
    );
  });
}
