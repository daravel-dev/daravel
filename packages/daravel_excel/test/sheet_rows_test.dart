import 'dart:convert';
import 'dart:math';

import 'package:daravel_excel/src/sheet_rows.dart';
import 'package:daravel_excel/src/xml_chunks.dart';
import 'package:daravel_excel/src/zip.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart' show XmlParserException;
import 'package:xml/xml_events.dart';

/// The rows of a sheet from XML cut anywhere, and how much of it is held.
void main() {
  /// Reads [xml] in chunks as long as [length] tells, with [maxHeld]; every
  /// `held` after a chunk goes to [onHeld] with how much was read.
  List<SheetRow> read(
    String xml, {
    int maxHeld = 1 << 40,
    int Function()? length,
    void Function(int held, int read)? onHeld,
  }) {
    final rows = SheetRows('sheet1.xml', const [
      'zero',
      'one',
    ], maxHeld: maxHeld);
    final bytes = utf8.encode(xml);
    final result = <SheetRow>[];
    for (var at = 0; at < bytes.length;) {
      final end = min(bytes.length, at + (length?.call() ?? bytes.length));
      result.addAll(rows.add(bytes.sublist(at, end)));
      at = end;
      onHeld?.call(rows.held, at);
    }
    return result..addAll(rows.close());
  }

  /// The rows of [xml] in the element that holds the rows of a sheet.
  List<SheetRow> readData(
    String xml, {
    int maxHeld = 1 << 40,
    int Function()? length,
  }) => read('<sheetData>$xml</sheetData>', maxHeld: maxHeld, length: length);

  Matcher refused(String message) => throwsA(
    isA<ZipFormatException>().having(
      (e) => e.message,
      'message',
      contains(message),
    ),
  );

  String show(List<SheetRow> rows) =>
      [for (final row in rows) '${row.number}: ${row.cells}'].join('\n');

  Matcher tooLarge(int maxHeld) => throwsA(
    isA<ZipFormatException>().having(
      (e) => e.message,
      'message',
      'One row of sheet1.xml inflates beyond $maxHeld bytes.',
    ),
  );

  test('cells and texts outside a row are ignored', () {
    final rows = read(
      '<worksheet><c><v>1</v></c><t>a</t><v>2</v><sheetData>'
      '<c t="inlineStr"><is><t>b</t></is></c>'
      '<row r="3"><c><v>3</v></c></row><c><v>4</v></c>'
      '<row/><c><v>5</v></c></row><row><c><v>6</v></c></row>'
      '</sheetData></worksheet>',
    );
    expect(show(rows), '3: [3]\n4: []\n5: [6]');
  });

  test('a row within a row ends nothing, and its cells are ignored', () {
    final rows = readData(
      '<row r="1"><c><v>1</v></c><row/><row r="9"><c><v>8</v></c></row>'
      '<c><v>2</v></c></row><row><c><v>3</v></c></row>',
    );
    expect(show(rows), '1: [1, 2]\n2: [3]');
  });

  test('the text of a cell that a row left open is not in the next row', () {
    final rows = readData(
      '<row><c t="str"><v>a</row><row>b</c><c t="str">c</c></row>'
      '<row><c t="inlineStr"><t>d</row><row>e<c t="inlineStr">f</c></row>',
    );
    expect(show(rows), '1: []\n2: []\n3: []\n4: []');
  });

  test('a last row that was cut off is left out', () {
    const start = '<worksheet><sheetData><row><c><v>1</v></c></row>';
    expect(show(read('$start<row><c/>')), '1: [1]');
  });

  test('rows in a row that never ends are an error, after those before it', () {
    final rows = SheetRows('sheet1.xml', const [], maxHeld: 1000);
    final sheet = utf8.encode('<sheetData><row/><row><c/><row><c/>');
    expect(rows.add(sheet), hasLength(1));
    expect(
      () => rows.close().toList(),
      refused('The rows of sheet1.xml are not closed.'),
    );
  });

  test('nothing is held of the elements that are open outside a row', () {
    for (final sheet in [
      '${'<z a="xxxxxxxxxxx">' * 900}<row/>',
      '<row/>${'</z>' * 5000}',
    ]) {
      final rows = read(
        '<sheetData>$sheet',
        maxHeld: 100,
        length: () => 64,
        onHeld: (held, _) => expect(held, lessThan(64)),
      );
      expect(rows, hasLength(1));
    }
  });

  group('without end, whatever the chunks, is refused:', () {
    const outside = {
      'a comment': ('<!--', 'x> '),
      'a tag': ('<mergeCell ref="', 'x>'),
      'a tag without a >': ('<mergeCell ref="', 'x'),
      'CDATA': ('<![CDATA[', 'x>'),
      'a text without a >': ('', 'x'),
      'a row': ('<row>', '<c><v>1</v></c>'),
      'the text of a cell': ('<row><c t="str"><v>', 'x>'),
      'a row after an empty one in it': ('<row><row/>', '<c><v>1</v></c>'),
      'rows in a row': ('<row>', '<row/>'),
      'a row after a text': ('y<row spans="x">', '<c><v>1</v></c>'),
    };
    for (final MapEntry(key: name, value: (start, part)) in outside.entries) {
      test(name, () {
        for (final chunk in [1, 7, 64, 500, 5000]) {
          final sheet =
              '<worksheet><sheetData>$start'
              '${part * (20000 ~/ part.length)}';
          var most = 0;
          expect(
            () => read(
              sheet,
              maxHeld: 3000,
              length: () => chunk,
              onHeld: (held, _) => most = max(most, held),
            ),
            tooLarge(3000),
            reason: 'chunks of $chunk',
          );
          expect(most, lessThanOrEqualTo(3000));
        }
      });
    }
  });

  test('what is outside a row may go on without end: nothing is held', () {
    for (final (start, part) in [
      ('<sheetData>', '<c t="inlineStr"><is><t>x</t></is></c>'),
      ('<sheetData><row/>', '<c><v>1</v></c>x> '),
      ('<sheetData></row>', '<!-- x> -->'),
      ('<sheetData/>', '<row><c><v>1</v></c></row>'),
    ]) {
      read(
        '<worksheet>$start${part * 900}',
        maxHeld: 300,
        length: () => 64,
        // The last chunk, and the part that it begins in.
        onHeld: (held, _) => expect(held, lessThan(64 + part.length)),
      );
    }
  });

  test('what follows a long comment is not counted with it', () {
    for (final chunk in [16, 100, 999]) {
      final rows = readData(
        '<!--${'x> ' * 900}-->${'<row><c><v>1</v></c></row>' * 1000}',
        maxHeld: 4000,
        length: () => chunk,
      );
      expect(rows, hasLength(1000));
    }
  });

  test('rows count only in sheetData', () {
    // As Excel writes a form control.
    const anchor =
        '<anchor><from><xdr:col>1</xdr:col><xdr:row>2</xdr:row></from>'
        '<to><xdr:row>4</xdr:row></to></anchor>';
    for (final (xml, rows) in [
      ('$anchor<sheetData><row><c><v>1</v></c></row></sheetData>', '1: [1]'),
      ('<sheetData><row/><row/></sheetData>$anchor', '1: []\n2: []'),
      ('<sheetData/>$anchor<row/>', ''),
      ('<x:sheetData xmlns:x="m"><x:row/></x:sheetData><x:row/>', '1: []'),
      // It ends where no row is open.
      ('<sheetData><row></sheetData><c/></row><row/></sheetData>', null),
    ]) {
      final read_ = read('<worksheet xmlns="m">$xml</worksheet>');
      if (rows == null) {
        expect(read_, hasLength(2));
      } else {
        expect(show(read_), rows);
      }
    }
  });

  test('a cell counts once, however many ends it has', () {
    final rows = readData(
      '<row><c><v>1</v></c></c></c><c><v>2</v></c></row>'
      '<row></c><c r="C2"><v>3</v></c></row>',
    );
    expect(show(rows), '1: [1, 2]\n2: [null, null, 3]');
  });

  group('a document type declaration is refused', () {
    const declaration = '<!DOCTYPE a [<!ENTITY b "c">]>';

    test('wherever it stands and is cut, before it ends', () {
      for (final before in [
        '',
        '<?xml version="1.0"?>\n',
        '<!-- a --><worksheet a=">">',
        '<worksheet><sheetData><row><c t="str"><v>a',
        '<v><![CDATA[a]]>',
        '<!---->',
      ]) {
        final sheet = utf8.encode('$before$declaration');
        final seen = utf8.encode('$before<!DOCTYPE').length;
        for (var cut = 0; cut < seen; cut++) {
          final rows = SheetRows('sheet1.xml', const [], maxHeld: 1 << 40);
          expect(rows.add(sheet.sublist(0, cut)).toList(), isEmpty);
          expect(
            () => rows.add(sheet.sublist(cut, seen)).toList(),
            refused('sheet1.xml has a document type declaration'),
            reason: '$before, cut at $cut',
          );
        }
      }
    });

    test('and cannot hide behind a ?> in the quotes of an XML declaration', () {
      for (final sheet in [
        '<sheetData><row/><?xml a="?><b c=\'"?>$declaration\'><row/>',
        '<?xml a="?><b c=\'"?><z/><d e="\'><f g=\'"/>$declaration\'/>',
        "<?xml\u00a0a='?><b c=\"'?>$declaration\">",
      ]) {
        for (final chunk in [1, 7, 30, 50, 1000]) {
          expect(
            () => read(sheet, length: () => chunk),
            refused('sheet1.xml has a ?> within quotes'),
            reason: '$sheet in chunks of $chunk',
          );
        }
      }
      const honest = '<?xml version="1.0" encoding=\'UTF-8\'?>';
      const others = '<?x don\'t "?><?xmlx "?><?xml?><?xml ?><?xml a="?"?>';
      expect(read('$honest$others<sheetData><row/>'), hasLength(1));
    });

    test('but not the same text in a cell, a comment or an attribute', () {
      const sheet =
          '<?a $declaration?><!-- $declaration <![CDATA[ -->'
          '<sheetData a="<!DOCTYPE a>" b=\'$declaration\'>'
          '<row><c t="str"><v><![CDATA[$declaration --> ]>]]]></v></c>'
          '<c t="str"><v>&lt;!DOCTYPE a></v></c></row></sheetData>';
      final bytes = utf8.encode(sheet);
      for (var cut = 0; cut <= bytes.length; cut++) {
        final rows = SheetRows('sheet1.xml', const [], maxHeld: 1 << 40);
        expect(
          show([
            ...rows.add(bytes.sublist(0, cut)),
            ...rows.add(bytes.sublist(cut)),
            ...rows.close(),
          ]),
          '1: [$declaration --> ]>], <!DOCTYPE a>]',
          reason: 'cut at $cut',
        );
      }
    });
  });

  test('a tag has no more than 1024 attributes', () {
    String tag(String attribute, int count) => '<row${attribute * count}/>';
    for (final attribute in [' a="1 2 3"', "\n\ta='1 2 3'", ' a']) {
      expect(readData(tag(attribute, 1024)), hasLength(1));
      expect(
        () => readData(tag(attribute, 1025)),
        refused('more than 1024 attributes'),
      );
    }
    // The decoder takes these for spaces as well.
    for (final space in ['\u000b', '\u0085', '\u00a0', '\u2003', '\u3000']) {
      expect(
        () => readData(tag('${space}a', 1025)),
        refused('more than 1024 attributes'),
      );
    }
    expect(
      () => read('<?xml${' a="1"' * 1025}?>'),
      refused('more than 1024 attributes'),
    );
  });

  test('what is no XML is refused where it stands, after the rows before', () {
    for (final wrong in [
      '<>',
      '< a>',
      '<a b">">',
      '<!doctype a>',
      '<![cdata[a]]>',
      '<!->',
      '</>',
      '<a =>',
      '<a b="1"c="2"/><1>',
    ]) {
      for (final chunk in [1, 5, 1000]) {
        final rows = SheetRows('sheet1.xml', const [], maxHeld: 1 << 40);
        final bytes = utf8.encode(
          '<sheetData><row/><row/>$wrong${'<row/>' * 50}</sheetData>',
        );
        final numbers = <int>[];
        expect(
          () {
            for (var at = 0; at < bytes.length; at += chunk) {
              final end = min(bytes.length, at + chunk);
              for (final row in rows.add(bytes.sublist(at, end))) {
                numbers.add(row.number);
              }
            }
          },
          throwsFormatException,
          reason: '$wrong in chunks of $chunk',
        );
        expect(numbers, [1, 2], reason: '$wrong in chunks of $chunk');
      }
    }
  });

  test('markup put together at random ends where the decoder ends it', () {
    // Pieces that open and close quotes and markup, in any order.
    const pieces = [
      ...['<?xml ', '<?xml', '<?x ', '?>', '?', '<!--', '-->', '--', '->'],
      ...['<![CDATA[', ']]>', ']', '<!DOCTYPE a [', ']>', '<!', '<a', '</a'],
      ...[' b="', " b='", ' b=', '"', "'", '/>', '>', '>', '<', ' ', '='],
      ...['\u00a0', 'x', 'é', '&amp;', '&', '<a>', '<b c="d"/>', '</a>'],
    ];
    var read = 0;
    var documentTypes = 0;
    for (var seed = 0; seed < 60000; seed++) {
      final random = Random(seed);
      final xml = [
        for (var i = 1 + random.nextInt(14); i > 0; i--)
          pieces[random.nextInt(pieces.length)],
      ].join();

      // What the decoder makes of it at once.
      final whole = <String>[];
      var isXml = true;
      try {
        XmlEventDecoder()
            .startChunkedConversion(_Events(whole))
            .addSlice(xml, 0, xml.length, true);
      } on XmlParserException {
        isXml = false;
      }
      final longest = [1, 4, 100][random.nextInt(3)];
      final (events, error) = _events(xml, () => 1 + random.nextInt(longest));

      final reason = 'seed $seed: $xml';
      expect(
        events.where((event) => event.startsWith('XmlDoctypeEvent')),
        isEmpty,
        reason: reason,
      );
      // Never another event than the decoder's own, in its order.
      expect(whole.take(events.length), events, reason: reason);
      if (error == null) {
        expect(events, whole, reason: reason);
        expect(isXml, isTrue, reason: reason);
        read++;
      } else if ('$error'.contains('document type')) {
        documentTypes++;
      } else if (isXml) {
        expect('$error', contains('?> within quotes'), reason: reason);
      }
    }
    // Each happens often enough to mean something.
    expect(read, greaterThan(3000));
    expect(documentTypes, greaterThan(3000));
  });

  test('random sheets, cut at random: held is exactly what is open, and what '
      'fits the limit is read as without one', () {
    var refusals = 0;
    var whole = 0;
    for (var seed = 0; seed < 3000; seed++) {
      final random = Random(seed);
      final sheet = _Sheet(random)..write();
      final xml = sheet.xml.toString();
      final longest = [1, 3, 20, 200, 1000][random.nextInt(5)];
      int length() => 1 + random.nextInt(longest);

      // Without a limit: the rows, and what is open is held.
      final ends = <int>[];
      final rows = read(
        xml,
        length: length,
        onHeld: (held, read) {
          ends.add(read);
          expect(held, sheet.heldAt(read), reason: 'seed $seed: $read');
        },
      );
      expect(show(rows), show(sheet.rows), reason: 'seed $seed');

      // With one, cut at the same places: refused when that is more.
      final maxHeld = 50 + random.nextInt(3000);
      final most = ends.map(sheet.heldAt).reduce(max);
      var next = 0;
      var from = 0;
      int again() {
        final chunk = ends[next] - from;
        from = ends[next++];
        return chunk;
      }

      if (most <= maxHeld) {
        whole++;
        expect(
          show(read(xml, maxHeld: maxHeld, length: again)),
          show(sheet.rows),
          reason: 'seed $seed',
        );
      } else {
        refusals++;
        expect(
          () => read(xml, maxHeld: maxHeld, length: again),
          tooLarge(maxHeld),
          reason: 'seed $seed',
        );
      }
    }
    // Both happen often enough to mean something.
    expect(refusals, greaterThan(300));
    expect(whole, greaterThan(300));
  });
}

/// What [xml] gives when it is cut into chunks as long as [length] tells: each
/// event as text, then what was thrown.
(List<String>, Object?) _events(String xml, int Function() length) {
  final chunks = XmlChunks('a.xml');
  final bytes = utf8.encode(xml);
  final events = <String>[];
  try {
    for (var at = 0; at < bytes.length;) {
      final end = min(bytes.length, at + length());
      for (final event in chunks.add(bytes.sublist(at, end))) {
        chunks.pass(event);
        events.add('${event.runtimeType} $event');
      }
      chunks.check();
      at = end;
    }
    for (final event in chunks.close()) {
      events.add('${event.runtimeType} $event');
    }
  } on Exception catch (e) {
    return (events, e);
  }
  return (events, null);
}

/// Writes down the events of a decoder.
final class _Events implements Sink<List<XmlEvent>> {
  _Events(this._events);

  final List<String> _events;

  @override
  void add(List<XmlEvent> data) =>
      _events.addAll(data.map((event) => '${event.runtimeType} $event'));

  @override
  void close() {}
}

/// Writes a sheet of random parts, nested as no spreadsheet does, and knows
/// by itself which rows it has and what is open at each byte.
final class _Sheet {
  _Sheet(this._random);

  final Random _random;
  final StringBuffer xml = StringBuffer();
  final List<SheetRow> rows = [];

  int _bytes = 0;

  /// How many rows are open behind the part that is added.
  int _depth = 0;
  int _number = 0;
  List<Object?> _cells = [];

  /// Where each tag and comment outside a row ends: what is read from there
  /// on is held.
  final List<int> _free = [0];

  /// How much is held once [read] bytes are read.
  int heldAt(int read) => read - _free.lastWhere((free) => free <= read);

  /// Adds [part], a tag, a comment, a CDATA section or a text.
  void _add(String part) {
    xml.write(part);
    _bytes += utf8.encode(part).length;
    if (_depth == 0 && part.startsWith('<')) {
      _free.add(_bytes);
    }
  }

  bool _chance(int percent) => _random.nextInt(100) < percent;

  String _raw() => [
    for (var i = _random.nextInt(_chance(5) ? 300 : 8); i > 0; i--)
      const ['a', 'é', '漢', '😀', ' ', '1', '>', '\n'][_random.nextInt(8)],
  ].join();

  /// A text and how it is written.
  (String, String) _text() {
    final raw = _raw();
    if (_chance(15)) {
      final tail = ']' * _random.nextInt(3);
      return ('$raw$tail', '<![CDATA[$raw$tail]]>');
    }
    final tail = _chance(30) ? '&<"' : '';
    return ('$raw$tail', '$raw${tail.isEmpty ? '' : '&amp;&lt;&#34;'}');
  }

  void write() {
    _add('<worksheet>');
    _add('<sheetData>');
    for (var i = _random.nextInt(12); i > 0; i--) {
      _part();
    }
    while (_depth > 0) {
      _endRow();
    }
    _add('</sheetData>');
    _add('</worksheet>');
  }

  void _part() {
    switch (_random.nextInt(10)) {
      case 0:
        _add(
          _chance(50)
              ? '<!--${_raw()}${'-' * _random.nextInt(3)}-->'
              : '<?x ${_raw()}${_chance(50) ? '? >' : '??'}?>',
        );
      case 1:
        // Sometimes not closed.
        _add('<mergeCell ref="${_raw()}"${_chance(80) ? '/' : ''}>');
      case 2:
        final (_, written) = _text();
        _pieces(written).forEach(_add);
      case 3 || 4:
        _cell();
      case 5:
        _row(empty: true);
      default:
        _row(empty: false);
        for (var i = _random.nextInt(_chance(10) ? 60 : 6); i > 0; i--) {
          _chance(12) ? _part() : _cell();
        }
        if (_depth > 1 || _chance(90)) {
          _endRow();
        }
    }
  }

  void _row({required bool empty}) {
    final given = _chance(30) ? _number + 1 + _random.nextInt(3) : null;
    final attributes =
        '${given == null ? '' : ' r="$given"'}'
        '${_chance(20) ? ' spans="${_raw()}"' : ''}';
    if (_depth == 0) {
      _number = given ?? _number + 1;
      if (empty) {
        rows.add(SheetRow(_number, const []));
      } else {
        _depth = 1;
        _add('<row$attributes>');
        return;
      }
    }
    _add('<row$attributes${empty ? '/' : ''}>');
    if (!empty) {
      _depth++;
    }
  }

  void _endRow() {
    _depth--;
    _add('</row>');
    if (_depth == 0) {
      rows.add(SheetRow(_number, _cells));
      _cells = [];
    }
  }

  void _cell() {
    final (text, written) = _text();
    final Object? value;
    final String cell;
    switch (_random.nextInt(4)) {
      case 0:
        value = _random.nextInt(1000);
        cell = '<c><v>$value</v></c>';
      case 1:
        value = 'one';
        cell = '<c t="s"><v>1</v></c>';
      case 2:
        value = text;
        cell = '<c t="str"><f>x</f><v>$written</v></c>';
      default:
        value = text;
        cell = '<c t="inlineStr"><is><t>$written</t></is></c>';
    }
    _pieces(cell).forEach(_add);
    if (_depth == 1) {
      _cells.add(value);
    }
  }

  static Iterable<String> _pieces(String xml) => RegExp(
    r'<!\[CDATA\[.*?\]\]>|<[^>]*>|[^<]+',
    dotAll: true,
  ).allMatches(xml).map((match) => match[0]!);
}
