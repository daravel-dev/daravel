import 'dart:convert';

import 'package:daravel_excel/daravel_excel.dart';
import 'package:daravel_excel/src/zip.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/growth.dart';

const int _mib = 1024 * 1024;

/// A workbook of one sheet, whose XML [sheet] writes; its bytes.
Future<List<int>> _workbook(
  void Function(void Function(String) add) sheet,
) async {
  final base = await Excel.raw(_OneCell(), ExcelType.xlsx);
  final zip = await ZipReader.open(RandomAccessSource.bytes(base));
  final writer = ZipStreamWriter.buffered();
  for (final name in zip.entries.keys) {
    final entry = writer.entry(name);
    if (name.startsWith('xl/worksheets/')) {
      sheet(entry.addString);
    } else {
      entry.addString(await utf8.decodeStream(zip.read(name)));
    }
    entry.close();
  }
  writer.finish();
  return [for (final part in writer.take()) ...part];
}

final class _OneCell implements FromCollection {
  @override
  List<Object?> collection() => [
    [1],
  ];
}

/// A workbook whose parts are what [parts] says, by their path; the others are
/// those of a workbook with one cell. Its bytes.
Future<List<int>> _workbookOf(Map<String, String> parts) async {
  final base = await Excel.raw(_OneCell(), ExcelType.xlsx);
  final zip = await ZipReader.open(RandomAccessSource.bytes(base));
  final writer = ZipStreamWriter.buffered();
  for (final name in {...zip.entries.keys, ...parts.keys}) {
    writer.entry(name)
      ..addString(parts[name] ?? await utf8.decodeStream(zip.read(name)))
      ..close();
  }
  writer.finish();
  return [for (final part in writer.take()) ...part];
}

/// Reads the text of each cell, to skip the rows that are empty.
final class _FilledRows with SkipsEmptyRows implements ToCollection {
  int? rows;

  @override
  void collection(List<Map<String, Object?>> rows) => this.rows = rows.length;
}

const String _relationships = 'xl/_rels/workbook.xml.rels';
const String _workbookPart = 'xl/workbook.xml';
const String _strings = 'xl/sharedStrings.xml';

String _relationshipsOf(Map<String, String> targets) =>
    '<Relationships>${[for (final MapEntry(key: id, value: target) in targets.entries) //
    '<Relationship Id="$id" Type="http://x/${target.contains('sheets/') ? 'worksheet' : 'sharedStrings'}" Target="$target"/>'].join()}</Relationships>';

/// The rows of the only sheet of [bytes].
Stream<SheetRow> _rows(List<int> bytes) async* {
  final reader = await XlsxReader.open(RandomAccessSource.bytes(bytes));
  try {
    yield* reader.rows(reader.sheets.single);
  } finally {
    await reader.close();
  }
}

/// Adds [part] until more than the reader's limit is written.
void _pastLimit(void Function(String) add, String part) =>
    _add(add, part, XlsxReader.maxPartBytes + _mib);

/// Adds [part] until [bytes] are written.
void _add(void Function(String) add, String part, int bytes) {
  final block = part * (_mib ~/ part.length);
  for (var i = 0; i <= bytes ~/ block.length; i++) {
    add(block);
  }
}

void main() {
  final tooLarge = throwsA(
    isA<ZipFormatException>().having(
      (e) => '$e',
      'message',
      contains('${XlsxReader.maxPartBytes} bytes'),
    ),
  );

  group('one row of a sheet is read up to the limit:', () {
    final sheets = <String, void Function(void Function(String))>{
      'the text of a cell': (add) {
        add('<worksheet><sheetData><row><c t="inlineStr"><is><t>');
        _pastLimit(add, 'x');
        add('</t></is></c></row></sheetData></worksheet>');
      },
      'an attribute with a > in it': (add) {
        add('<worksheet><sheetData><row spans="');
        _pastLimit(add, '${'x' * 1023}>');
        add('"/></sheetData></worksheet>');
      },
      'a comment': (add) {
        add('<worksheet><!--');
        _pastLimit(add, 'x> ');
        add('--><sheetData><row/></sheetData></worksheet>');
      },
      'the cells of a row together': (add) {
        add('<worksheet><sheetData><row>');
        _pastLimit(add, '<c r="A1" t="str"><v>${'x' * 4096}</v></c>');
        add('</row></sheetData></worksheet>');
      },
      'the cells after an empty row in the row': (add) {
        add('<worksheet><sheetData><row><row/>');
        _pastLimit(add, '<c r="A1" t="str"><v>${'x>' * 2048}</v></c>');
        add('</row></sheetData></worksheet>');
      },
    };
    for (final MapEntry(key: name, value: sheet) in sheets.entries) {
      test(name, () async {
        await expectLater(
          _rows(await _workbook(sheet)).drain<void>(),
          tooLarge,
        );
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  });

  // The file has the text once, however many columns it is the heading of.
  test('one long heading of all columns is made a key once', () async {
    Future<List<int>> workbook(int columns) => _workbookOf({
      _relationships: _relationshipsOf({
        'rId1': 'worksheets/sheet1.xml',
        'rId2': 'sharedStrings.xml',
      }),
      _strings: '<sst><si><t>${'Name of ' * (columns ~/ 4)}</t></si></sst>',
      'xl/worksheets/sheet1.xml':
          '<worksheet><sheetData>'
          '<row>${'<c t="s"><v>0</v></c>' * columns}</row>'
          '<row><c><v>7</v></c></row></sheetData></worksheet>',
    });
    final books = {
      for (final columns in [128, 2048]) columns: await workbook(columns),
    };
    await expectLinear(2048, (columns) {
      return () => Excel.toArray(
        books[columns]!,
        headingRow: true,
        type: ExcelType.xlsx,
      );
    });
    final row = (await Excel.toArray(
      books[128]!,
      headingRow: true,
      type: ExcelType.xlsx,
    )).single.single;
    expect(row, {('name_of_' * 32).substring(0, 255): null});
  });

  // Laravel reads a shared text up to there too, and Excel writes no longer
  // one.
  test('a shared text is read up to what a cell holds', () async {
    Future<List<Object?>> cells(String text) async {
      final bytes = await _workbookOf({
        _relationships: _relationshipsOf({
          'rId1': 'worksheets/sheet1.xml',
          'rId2': 'sharedStrings.xml',
        }),
        _strings:
            '<sst><si><t>$text</t></si>'
            '<si><r><t>$text</t></r><r><t>b</t></r></si></sst>',
        'xl/worksheets/sheet1.xml':
            '<worksheet><sheetData><row><c t="s"><v>0</v></c>'
            '<c t="s"><v>1</v></c></row></sheetData></worksheet>',
      });
      return (await _rows(bytes).single).cells;
    }

    final most = 'x' * 32767;
    expect(await cells('x'), ['x', 'xb']);
    expect(await cells(most), [most, most]);
    expect(await cells('${most}y'), [most, most]);
    // Not half of a character.
    final before = 'x' * 32766;
    expect(await cells('$before😀'), [before, before]);
  });

  test('rows that share a long text are read in time that goes with their '
      'number', () async {
    Future<List<int>> workbook(int rows) => _workbookOf({
      _relationships: _relationshipsOf({
        'rId1': 'worksheets/sheet1.xml',
        'rId2': 'sharedStrings.xml',
      }),
      _strings: '<sst><si><t>${' ' * (64 * rows)}</t></si></sst>',
      'xl/worksheets/sheet1.xml':
          '<worksheet><sheetData>'
          '${'<row><c t="s"><v>0</v></c></row>' * rows}'
          '<row><c><v>7</v></c></row></sheetData></worksheet>',
    });
    final books = {
      for (final rows in [512, 8192]) rows: await workbook(rows),
    };
    await expectLinear(8192, (rows) {
      return () async {
        final import = _FilledRows();
        await Excel.import(
          import,
          books[rows]!,
          type: ExcelType.xlsx,
          transaction: false,
        );
        expect(import.rows, 1);
        return import;
      };
    });
  });

  test('a sheet larger than the limit is read to its end', () async {
    // Rows, half the limit, then what no row holds.
    final cell = '<c t="inlineStr"><is><t>${'x' * 65000}</t></is></c>';
    final bytes = await _workbook((add) {
      add('<worksheet><sheetData>');
      _add(add, '<row>$cell</row>', XlsxReader.maxPartBytes ~/ 2);
      add('</sheetData><mergeCells>');
      _pastLimit(add, '<mergeCell ref="${'A1:B2 ' * 1000}"/>');
      add('</mergeCells></worksheet>');
    });
    var rows = 0;
    await for (final row in _rows(bytes)) {
      rows++;
      expect((row.cells.single! as String).length, 65000);
    }
    expect(rows, greaterThan(XlsxReader.maxPartBytes ~/ 2 ~/ 65200));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'a cell of several megabytes keeps its text, entities included',
    () async {
      // Longer than a chunk, with a > and an entity at every place of one.
      final text = List.generate(300000, (i) => 'a > b & é $i\n').join();
      final bytes = await _workbook((add) {
        final escaped = text
            .replaceAll('&', '&amp;')
            .replaceAll('b ', 'b&#32;');
        add('<worksheet><sheetData><row><c t="inlineStr"><is><t>$escaped</t>');
        add('</is></c><c t="str"><v>${'y' * 200000}</v></c>');
        add('<c t="str"><v><![CDATA[${'<z> ' * 50000}]]></v></c></row>');
        add('</sheetData></worksheet>');
      });
      final row = await _rows(bytes).single;
      expect(row.cells[0] == text, isTrue);
      expect(row.cells[1], 'y' * 200000);
      expect(row.cells[2], '<z> ' * 50000);
    },
  );

  group('a document type declaration is refused in', () {
    const declaration = '<!DOCTYPE a [<!ENTITY b "c">]>';
    final parts = {
      _relationships: _relationshipsOf({
        'rId1': 'worksheets/sheet1.xml',
        'rId2': 'sharedStrings.xml',
      }),
      _workbookPart:
          '<workbook><sheets><sheet name="a" r:id="rId1"/></sheets></workbook>',
      _strings: '<sst><si><t>text</t></si></sst>',
      'xl/worksheets/sheet1.xml':
          '<worksheet><sheetData><row><c t="s"><v>0</v></c></row></sheetData>'
          '</worksheet>',
    };
    test('no part when there is none', () async {
      expect((await _rows(await _workbookOf(parts)).single).cells, ['text']);
      // Nor when it is a comment.
      final commented = await _workbookOf({
        for (final MapEntry(key: path, value: xml) in parts.entries)
          path: '<!-- $declaration -->$xml',
      });
      expect((await _rows(commented).single).cells, ['text']);
    });
    for (final path in parts.keys) {
      test(path, () async {
        // Without an end, and with much in it that the decoder would try.
        for (final start in [
          declaration,
          '<!DOCTYPE a [${'<!-- ' * 200000}',
          '<!DOCTYPE a [${'<!ELEMENT ' * 100000}',
        ]) {
          final bytes = await _workbookOf({
            ...parts,
            path: '$start${parts[path]}',
          });
          await expectLater(
            _rows(bytes).drain<void>(),
            throwsA(
              isA<ZipFormatException>().having(
                (e) => e.message,
                'message',
                contains('$path has a document type declaration'),
              ),
            ),
          );
        }
      });
    }
  });

  test('two sheets that are the same part are refused', () async {
    final bytes = await _workbookOf({
      _relationships: _relationshipsOf({
        'rId1': 'worksheets/sheet1.xml',
        'rId2': '/xl/worksheets/sheet1.xml',
      }),
      _workbookPart:
          '<workbook><sheets><sheet name="a" r:id="rId1"/>'
          '<sheet name="b" r:id="rId2"/></sheets></workbook>',
    });
    await expectLater(
      XlsxReader.open(RandomAccessSource.bytes(bytes)),
      throwsA(isA<ZipFormatException>()),
    );
  });

  test('a workbook has no more than 65,536 relationships', () async {
    Future<XlsxReader> open(int count) async => XlsxReader.open(
      RandomAccessSource.bytes(
        await _workbookOf({
          _relationships: _relationshipsOf({
            for (var i = 1; i < count; i++) 'x$i': 'externalLinks/$i.xml',
            'rId1': 'worksheets/sheet1.xml',
          }),
        }),
      ),
    );
    expect((await open(65536)).sheets, hasLength(1));
    await expectLater(
      open(65536 + 1),
      throwsA(
        isA<ZipFormatException>().having(
          (e) => e.message,
          'message',
          contains('more than 65536 relationships'),
        ),
      ),
    );
  });

  test('entries of the ZIP that share their data are refused', () async {
    final writer = ZipStreamWriter.buffered();
    for (final name in ['a', 'b']) {
      writer.entry(name)
        ..addString('text of $name')
        ..close();
    }
    writer.finish();
    final bytes = [for (final part in writer.take()) ...part];
    final zip = await ZipReader.open(RandomAccessSource.bytes(bytes));
    expect(await utf8.decodeStream(zip.read('b')), 'text of b');

    // The second record of the directory gets the place of the first.
    final second = _lastIndexOf(bytes, [0x50, 0x4b, 1, 2]);
    bytes.setRange(second + 42, second + 46, [0, 0, 0, 0]);
    await expectLater(
      ZipReader.open(RandomAccessSource.bytes(bytes)),
      throwsA(
        isA<ZipFormatException>().having(
          (e) => e.message,
          'message',
          'Two entries of the ZIP overlap.',
        ),
      ),
    );
  });

  test('a lone </si> adds no string', () async {
    final bytes = await _workbookOf({
      _relationships: _relationshipsOf({
        'rId1': 'worksheets/sheet1.xml',
        'rId2': 'sharedStrings.xml',
      }),
      _workbookPart:
          '<workbook><sheets><sheet name="a" r:id="rId1"/></sheets></workbook>',
      _strings: '<sst><si><t>a</t></si></si></si><si/><si><t>b</t></si></sst>',
      'xl/worksheets/sheet1.xml':
          '<worksheet><sheetData><row><c t="s"><v>0</v></c><c t="s"><v>1</v>'
          '</c><c t="s"><v>2</v></c><c t="s"><v>3</v></c></row></sheetData>'
          '</worksheet>',
    });
    expect((await _rows(bytes).single).cells, ['a', '', 'b']);
  });
}

int _lastIndexOf(List<int> bytes, List<int> part) {
  var at = bytes.length - part.length;
  while (!Iterable<int>.generate(part.length)
      .every((i) => bytes[at + i] == part[i])) {
    at--;
  }
  return at;
}
