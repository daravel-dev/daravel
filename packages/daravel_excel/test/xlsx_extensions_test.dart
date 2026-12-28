import 'dart:typed_data';

import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/zip.dart' show ZipStreamWriter;
import 'package:test/test.dart';

const String _main =
    'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
const String _strict = 'http://purl.oclc.org/ooxml/spreadsheetml/main';

/// The namespaces that Excel declares in a workbook.
const String _extensions =
    'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" '
    'xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" '
    'xmlns:x15="http://schemas.microsoft.com/office/spreadsheetml/2010/11/main" '
    'xmlns:x14="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main" '
    'mc:Ignorable="x14 x15"';

const String _sheets =
    '<sheets><sheet name="S" sheetId="1" r:id="r1"/></sheets>';

/// What Excel 2013 and later write at the end of a workbook.
const String _chartTracking =
    '<extLst><ext uri="{140A7094-0E35-4892-8432-C4D2E57EDEB5}" '
    'xmlns:x15="http://schemas.microsoft.com/office/spreadsheetml/2010/11/main">'
    '<x15:workbookPr chartTrackingRefBase="1"/></ext></extLst>';

/// A workbook with these parts within their roots.
Future<XlsxReader> _open({
  String workbook = _sheets,
  String sheet = '<sheetData/>',
  String shared = '',
  String rels = '',
  String namespace = _main,
  String? sheetPart,
}) {
  final zip = ZipStreamWriter.buffered();
  void part(String name, String root, String text) => zip.entry(name)
    ..addString('<$root xmlns="$namespace" $_extensions>$text</$root>')
    ..close();
  part('xl/workbook.xml', 'workbook', workbook);
  if (sheetPart == null) {
    part('xl/sheet1.xml', 'worksheet', sheet);
  } else {
    zip.entry('xl/sheet1.xml')
      ..addString(sheetPart)
      ..close();
  }
  part('xl/sheet2.xml', 'worksheet', '<sheetData/>');
  part('xl/sharedStrings.xml', 'sst', shared);
  zip.entry('xl/_rels/workbook.xml.rels')
    ..addString(
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships" '
      'xmlns:x="other">'
      '<Relationship Id="r1" Type="t/worksheet" Target="sheet1.xml"/>'
      '<Relationship Id="r2" Type="t/worksheet" Target="sheet2.xml"/>'
      '<Relationship Id="r3" Type="t/sharedStrings" Target="sharedStrings.xml"/>'
      '$rels</Relationships>',
    )
    ..close();
  zip.finish();
  return XlsxReader.open(
    RandomAccessSource.bytes(
      Uint8List.fromList([for (final chunk in zip.take()) ...chunk]),
    ),
  );
}

Future<bool> _date1904(String workbook, {String namespace = _main}) async {
  final reader = await _open(workbook: workbook, namespace: namespace);
  await reader.close();
  return reader.date1904;
}

/// The rows of the first sheet, with their numbers.
Future<Map<int, List<Object?>>> _rows(
  String sheet, [
  String shared = '',
]) async {
  final reader = await _open(sheet: sheet, shared: shared);
  final rows = {
    await for (final row in reader.rows(reader.sheets.first))
      row.number: row.cells,
  };
  await reader.close();
  return rows;
}

/// An extension may have elements with the names of the format's own, in
/// another namespace (#949).
void main() {
  group('the date system is that of the workbookPr of the workbook', () {
    const pr = '<workbookPr date1904="1" defaultThemeVersion="166925"/>';

    test('not of the one that Excel 2013 adds in an extension', () async {
      expect(await _date1904('$pr$_sheets$_chartTracking'), isTrue);
      expect(
        await _date1904('$pr$_sheets$_chartTracking', namespace: _strict),
        isTrue,
        reason: 'a strict workbook',
      );
    });

    test('nor of another in an extension or an alternative', () async {
      for (final other in [
        '<x15:workbookPr date1904="1"/>',
        '<extLst><ext><x15:workbookPr date1904="1"/></ext></extLst>',
        '<extLst><ext xmlns="other"><workbookPr date1904="1"/></ext></extLst>',
        '<workbookPr xmlns="other" date1904="1"/>',
        '<mc:AlternateContent><mc:Choice Requires="x15"><workbookPr date1904="1"/></mc:Choice></mc:AlternateContent>',
      ]) {
        expect(await _date1904('$other$_sheets'), isFalse, reason: other);
        expect(
          await _date1904('$other<workbookPr/>$_sheets'),
          isFalse,
          reason: other,
        );
      }
    });

    test('and of the first', () async {
      expect(await _date1904('$pr<workbookPr/>$_sheets'), isTrue);
      expect(await _date1904('<workbookPr/>$pr$_sheets'), isFalse);
    });

    test('whatever prefix the namespace has', () async {
      expect(
        await _date1904('<m:workbookPr xmlns:m="$_main" date1904="1"/>'),
        isTrue,
      );
      expect(
        await _date1904(
          '<bookViews xmlns:m="$_main"><m:workbookView/></bookViews>'
          '<m:workbookPr xmlns:m="$_main" date1904="1"/>',
        ),
        isTrue,
      );
    });
  });

  test('a part with prefix after prefix for its elements is refused', () async {
    String sheet(int prefixes) => [
      for (var i = 0; i < prefixes; i++) '<a xmlns:p$i="$_main"/>',
      '<sheetData><row r="1"/></sheetData>',
    ].join();
    // And the default one.
    expect(await _rows(sheet(63)), {1: isEmpty});
    await expectLater(_rows(sheet(64)), throwsA(isA<ZipFormatException>()));
  });

  test('a sheet of an extension is not one of the workbook', () async {
    final reader = await _open(
      workbook:
          '<extLst><ext><x15:sheet name="X" r:id="r2"/></ext></extLst>'
          '<sheets><x15:sheet name="Y" r:id="r2"/>'
          '<sheet x15:name="Z" name="S" sheetId="1" r:id="r1"/></sheets>',
    );
    addTearDown(reader.close);
    expect([for (final sheet in reader.sheets) sheet.name], ['S']);
  });

  test('nor is a relationship of another namespace', () async {
    final reader = await _open(
      sheet: '<sheetData><row r="1"><c><v>1</v></c></row></sheetData>',
      rels: '<x:Relationship Id="r1" Type="t/worksheet" Target="sheet2.xml"/>',
    );
    addTearDown(reader.close);
    expect(await reader.rows(reader.sheets.first).toList(), hasLength(1));
  });

  group('what a program wrote without a thought for namespaces is read', () {
    const row = '<row r="1"><c r="A1"><v>1</v></c></row>';
    const own = 'xmlns="$_main"';

    for (final (what, sheet) in [
      (
        'rows',
        '<worksheet $own><sheetData xmlns="">$row</sheetData></worksheet>',
      ),
      (
        'a row',
        '<worksheet $own><sheetData>'
            '<row xmlns="" r="1"><c r="A1"><v>1</v></c></row></sheetData></worksheet>',
      ),
      (
        'a cell',
        '<worksheet $own><sheetData>'
            '<row r="1"><c xmlns="" r="A1"><v>1</v></c></row></sheetData></worksheet>',
      ),
      (
        'all but the root, which has a prefix',
        '<x:worksheet xmlns:x="$_main"><sheetData>$row</sheetData></x:worksheet>',
      ),
      ('the root', '<worksheet><sheetData $own>$row</sheetData></worksheet>'),
      (
        'nothing: a sheet of macros has a root of its own',
        '<xm:macrosheet $own xmlns:xm="http://schemas.microsoft.com/office/excel/2006/main">'
            '<sheetData>$row</sheetData></xm:macrosheet>',
      ),
    ]) {
      test('$what in a sheet', () async {
        final reader = await _open(sheetPart: sheet);
        addTearDown(reader.close);
        final rows = await reader.rows(reader.sheets.first).toList();
        expect(
          [for (final row in rows) row.cells],
          [
            [1],
          ],
        );
      });
    }

    test('sheets, relationships and shared strings', () async {
      final reader = await _open(
        workbook:
            '<sheets xmlns=""><sheet name="S" sheetId="1" r:id="r9"/></sheets>',
        rels: '<Relationship xmlns="" Id="r9" Type="t/worksheet" Target="sheet1.xml"/>',
        sheet: '<sheetData><row><c t="s"><v>0</v></c></row></sheetData>',
        shared: '<si xmlns=""><t>a</t></si>',
      );
      addTearDown(reader.close);
      expect([for (final sheet in reader.sheets) sheet.name], ['S']);
      expect((await reader.rows(reader.sheets.first).single).cells, ['a']);
    });

    test('but not what has a namespace, also as the default one', () async {
      final reader = await _open(
        sheetPart:
            '<x:worksheet xmlns:x="$_main" xmlns="other">'
            '<sheetData><row r="9"/></sheetData>'
            '<x:sheetData><row r="8"/><x:row r="1"/></x:sheetData>'
            '</x:worksheet>',
      );
      addTearDown(reader.close);
      final rows = await reader.rows(reader.sheets.first).toList();
      expect([for (final row in rows) row.number], [1]);
    });
  });

  test('a shared string has the texts of its own', () async {
    expect(
      await _rows(
        '<sheetData><row r="1"><c t="s"><v>0</v></c><c t="s"><v>1</v></c>'
            '</row></sheetData>',
        '<x15:si><x15:t>x</x15:t></x15:si>'
            '<si><t>a<x15:a>x</x15:a></t><extLst><ext><x15:t>x</x15:t><t>x</t></ext></extLst></si>'
            '<extLst><ext><si><t>x</t></si></ext></extLst>'
            '<si><r><t>b</t></r><x15:r><x15:t>x</x15:t></x15:r></si>',
      ),
      {
        1: ['a', 'b'],
      },
    );
  });

  group('the rows of a sheet are those of its own', () {
    test('not those of another sheetData', () async {
      const other =
          '<x14:sheetData><x14:row r="8"><x14:c><x14:v>8</x14:v></x14:c>'
          '</x14:row></x14:sheetData>';
      expect(
        await _rows(
          '$other<sheetData><row r="1"><c><v>1</v></c></row></sheetData>'
          '<extLst><ext>$other<sheetData><row r="9"/></sheetData></ext></extLst>',
        ),
        {
          1: [1],
        },
      );
    });

    test('nor rows, cells and values within them', () async {
      expect(
        await _rows(
          '<sheetData><x14:row r="7"/><x14:row r="8"><c><v>8</v></c></x14:row>'
          '<row r="1"><x14:c r="C1"><x14:v>3</x14:v></x14:c>'
          '<c r="A1"><v>1<x14:a>9</x14:a></v><extLst><ext><x14:v>9</x14:v><v>9</v></ext></extLst></c>'
          '<c r="B1" t="inlineStr"><is><t>b</t></is><x14:t>x</x14:t></c>'
          '<extLst><ext><c r="D1"><v>4</v></c></ext></extLst></row>'
          '<extLst><ext><row r="9"/></ext></extLst>'
          '<row r="2"><c><v>2</v></c></row></sheetData>',
        ),
        {
          1: [1, 'b'],
          2: [2],
        },
      );
    });

    test('nor how an inline text is spoken', () async {
      // As Excel writes a Japanese text with its furigana.
      const spoken = '<rPh sb="0" eb="2"><t>トウキョウ</t></rPh>';
      expect(
        await _rows(
          '<sheetData><row r="1">'
          '<c t="inlineStr"><is><t>東京</t>$spoken<phoneticPr fontId="1"/></is></c>'
          '<c t="inlineStr"><is><r><t>東</t></r><r><t>京</t></r>$spoken</is></c>'
          '<c t="inlineStr"><is><rPh sb="0" eb="1"/><t>都</t></is></c>'
          '</row></sheetData>',
        ),
        {
          1: ['東京', '東京', '都'],
        },
      );
    });

    test('and their attributes are those without a prefix', () async {
      expect(
        await _rows(
          '<sheetData><row x14:r="9" r="2">'
          '<c x14:r="Z9" r="B2" x14:t="s"><v>1</v></c></row></sheetData>',
        ),
        {
          2: [null, 1],
        },
      );
    });

    test('an extension that never ends does not hide rows', () async {
      for (final sheet in [
        '<sheetData><row r="1"/><x14:a><row r="2"/></sheetData>',
        '<sheetData><row r="1"/><x14:a><b><c><row r="2"/></sheetData>',
      ]) {
        await expectLater(
          _rows(sheet),
          throwsA(isA<ZipFormatException>()),
          reason: sheet,
        );
      }
    });
  });
}
