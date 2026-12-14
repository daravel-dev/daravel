import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// The type detected for [bytes], as `getMimeType()`.
String sniff(List<int> bytes) =>
    UploadedFile.fromBytes(bytes, name: 'upload.bin').mimeType;

const int headerLength = UploadedFile.headerLength;

/// Rows of a UTF-8 CSV, then ASCII up to [headerLength] - [cut], then
/// [char], so that the header ends [cut] bytes into [char].
Uint8List cutInside(String char, int cut, {String start = ''}) {
  final row = utf8.encode('名前,都市,価格\n');
  final bytes = <int>[...utf8.encode(start)];
  while (bytes.length + row.length <= headerLength - cut) {
    bytes.addAll(row);
  }
  while (bytes.length < headerLength - cut) {
    bytes.add(0x78); // x
  }
  bytes
    ..addAll(utf8.encode(char))
    ..addAll([for (var i = 0; i < 20; i++) ...row]);
  final header = bytes.sublist(0, headerLength);
  expect(
    () => utf8.decode(header),
    throwsFormatException,
    reason: 'the header must end inside "$char"',
  );
  return Uint8List.fromList(bytes);
}

/// Windows-1252 bytes of [text] (the characters this test uses).
List<int> cp1252(String text) => [
  for (final c in text.runes)
    switch (c) {
      0x20AC => 0x80, // €
      0x2026 => 0x85, // …
      0x201C => 0x93, // “
      0x201D => 0x94, // ”
      0x2013 => 0x96, // –
      < 0x100 => c,
      _ => throw ArgumentError('not in the test table: $c'),
    },
];

/// [text] as UTF-16 with a byte order mark, little-endian unless [big].
List<int> utf16(String text, {bool big = false}) => [
  ...big ? const [0xFE, 0xFF] : const [0xFF, 0xFE],
  for (final unit in text.codeUnits)
    ...big ? [unit >> 8, unit & 0xFF] : [unit & 0xFF, unit >> 8],
];

const String svgStart =
    '<?xml version="1.0" encoding="UTF-8"?>'
    '<svg xmlns="http://www.w3.org/2000/svg"><text>';

/// Headers of common binaries: none of them is text.
final Map<String, List<int>> binaries = {
  'ELF': [
    0x7F, 0x45, 0x4C, 0x46, 0x02, 0x01, 0x01, 0x00, //
    ...List.filled(8, 0), 0x02, 0x00, 0x3E, 0x00, 0x01, 0x00, 0x00, 0x00,
  ],
  'PE (MZ)': [
    0x4D, 0x5A, 0x90, 0x00, 0x03, 0x00, 0x00, 0x00, //
    0x04, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00,
    0xB8, ...List.filled(43, 0), 0x80, 0x00, 0x00, 0x00,
    ...utf8.encode('This program cannot be run in DOS mode.\r\r\n'),
  ],
  'OLE2 (doc, xls, msi)': [
    0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, //
    ...List.filled(16, 0), 0x3E, 0x00, 0x03, 0x00, 0xFE, 0xFF, 0x09, 0x00,
  ],
  'Mach-O': [0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01],
  'Java class': [0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x41],
  'WebAssembly': [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00],
  '7-Zip': [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04],
  'RAR': [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00],
  'SQLite': [...utf8.encode('SQLite format 3'), 0x00, 0x10, 0x00],
  'high bytes and a NUL': [0xE9, 0xE8, 0xFC, 0x00, 0xE0],
};

void main() {
  group('text uploads, as libmagic reads them', () {
    test('a UTF-8 CSV over 64 KiB is text wherever the header cuts a '
        'character', () {
      for (final (char, cut) in const [
        ('é', 1),
        ('日', 1),
        ('日', 2),
        ('😀', 1),
        ('😀', 2),
        ('😀', 3),
      ]) {
        final file = UploadedFile.fromBytes(
          cutInside(char, cut),
          name: 'cities.csv',
        );
        expect(file.mimeType, 'text/csv', reason: '$char cut after $cut');
        expect(file.extension, 'csv');
      }
    });

    test('a large SVG keeps its type when the header cuts a character', () {
      for (final (char, cut) in const [('日', 1), ('日', 2), ('😀', 3)]) {
        expect(
          sniff(cutInside(char, cut, start: '\u{FEFF}$svgStart')),
          'image/svg+xml',
          reason: 'the byte order mark is read as UTF-8, $char cut at $cut',
        );
      }
    });

    test('malformed UTF-8 elsewhere means 8-bit text, not UTF-8', () {
      // libmagic: "ISO-8859 text", so the byte order mark stays in front
      // of the markup and the file is text, not an SVG.
      final bom = utf8.encode('\u{FEFF}$svgStart');
      expect(
        sniff([...bom, 0xC3, 0x28, ...utf8.encode('</text></svg>')]),
        'text/plain',
      );
      expect(
        sniff([...bom, ...utf8.encode('</text></svg>'), 0xE6]),
        'text/plain',
        reason: 'only a header cut at 64 KiB is forgiven',
      );
      // A 64 KiB header whose last bytes are malformed, not incomplete.
      for (final tail in const [
        [0xE6, 0x41], // a lead byte, then ASCII
        [0x41, 0xA5], // a continuation byte without a lead
        [0xE6, 0x97, 0xA5, 0x97], // one continuation byte too many
        [0xC3, 0xA9, 0xC3, 0xA9, 0xC0], // C0 never starts a sequence
        [0x41, 0xF5], // nor does F5
        [0xE0, 0x80], // an overlong form
        [0xED, 0xA0], // a surrogate
        [0xF4, 0x90, 0x80], // past U+10FFFF
      ]) {
        final bytes = cutInside('日', 1, start: '\u{FEFF}$svgStart')
          ..setAll(headerLength - tail.length, tail);
        // Its rows make it CSV once it is not an SVG.
        expect(sniff(bytes), 'text/csv', reason: '$tail');
      }
      expect(
        sniff(utf8.encode('Hello w') + [0xC3] + utf8.encode('rld\n')),
        'text/plain',
      );
    });

    test('Windows-1252 and Latin-1 text is text', () {
      final excel = UploadedFile.fromBytes(
        cp1252(
          'Name;City;Price;Note\r\n'
          'José;München;€12;“fine”\r\n'
          'François;Zürich;5–7;…\r\n',
        ),
        name: 'export.csv',
      );
      // Semicolons: text, not CSV, for libmagic.
      expect(excel.mimeType, 'text/plain');
      expect(excel.extension, 'txt');
      expect(
        sniff(cp1252('Name,City,Price\r\nJosé,München,€12\r\nA,B,C\r\n')),
        'text/csv',
      );
      expect(sniff(latin1.encode('Café naïve résumé\n')), 'text/plain');
      expect(sniff(List.filled(200, 0xE9)), 'text/plain');
      final large = [
        for (var i = 0; i < 5000; i++) ...cp1252('José;München;€$i\r\n'),
      ];
      expect(large.length, greaterThan(headerLength));
      expect(sniff(large), 'text/plain');
    });

    test("control bytes follow libmagic's text_chars table", () {
      // encoding.c (PHP 8.2 to 8.5): BEL BS HT LF VT FF CR and ESC are
      // text; the other C0 controls and DEL never are; 0x80-0xFF are text.
      const text = {0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x1B};
      for (var byte = 0; byte < 256; byte++) {
        final isText = byte >= 0x20 && byte != 0x7F || text.contains(byte);
        expect(
          sniff([...utf8.encode('ab'), byte, ...utf8.encode('cd\n')]),
          isText ? 'text/plain' : 'application/octet-stream',
          reason: '0x${byte.toRadixString(16)}',
        );
      }
      expect(
        sniff(utf8.encode('\x1b[31mred\x1b[0m and ünïcode\n')),
        'text/plain',
      );
      expect(sniff(utf8.encode('ünïcode \x7f\n')), 'application/octet-stream');
    });

    test('UTF-16 with a byte order mark is text, as libmagic decides', () {
      expect(sniff(utf16('Hello wörld\r\nline 2\n')), 'text/plain');
      expect(sniff(utf16('Hello wörld\n', big: true)), 'text/plain');
      expect(sniff(utf16('日本語 😀 \x07\n')), 'text/plain');
      expect(sniff(utf16('$svgStart x</text></svg>')), 'image/svg+xml');
      // libmagic's JSON test reads the bytes: UTF-16 JSON is text to PHP.
      for (final big in [false, true]) {
        expect(
          sniff(utf16('{"a": [1, 2], "b": "ü"}\n', big: big)),
          'text/plain',
          reason: big ? 'big-endian' : 'little-endian',
        );
      }
      // A high surrogate cut at the end of the buffer.
      expect(sniff(utf16('ab😀').sublist(0, 8)), 'text/plain');
      for (final (what, text) in const [
        ('NUL', 'ab\x00cd'),
        ('DEL', 'ab\x7Fcd'),
        ('SOH', 'ab\x01cd'),
        ('U+FFFF', 'ab￿cd'),
        ('U+FFFE', 'ab￾cd'),
        ('U+FDD0', 'ab﷐cd'),
        ('a lone low surrogate', 'ab\uDC00cd'),
        ('a high surrogate without its low one', 'ab\uD83Dcd'),
      ]) {
        expect(sniff(utf16(text)), 'application/octet-stream', reason: what);
      }
      // Without a byte order mark the NUL bytes make it binary.
      expect(sniff(utf16('Hello').sublist(2)), 'application/octet-stream');
    });

    test('JSON is tested apart from text, as libmagic tests it', () {
      expect(
        sniff(utf8.encode('{"a": [1, 2], "b": "ü"}\n')),
        'application/json',
      );
      // PHP: application/json for JSON holding a DEL in a string.
      final fixture = File(
        'test/validation/fixtures/laravel_active_url_hosts.json',
      ).readAsBytesSync();
      expect(fixture, contains(0x7F));
      expect(sniff(fixture), 'application/json');
      final del = UploadedFile.fromBytes([
        ...utf8.encode('{"name": "x'),
        0x7F,
        ...utf8.encode('y", "city": "Köln"}\n'),
      ], name: 'data.json');
      expect(del.mimeType, 'application/json');
      expect(del.extension, 'json');
      expect(
        sniff([...utf8.encode(' [1, "'), 0x7F, ...utf8.encode('"]')]),
        'application/json',
      );
      expect(sniff(latin1.encode('{"city": "Köln\x7f"}')), 'application/json');
      // Not JSON: a lone string (libmagic wants an object or an array), a
      // NUL, a raw control character in a string (libmagic takes it,
      // jsonDecode does not), and a page, SVG or XML file with a DEL, which
      // PHP calls data too.
      for (final content in const [
        '"x\x7Fy"',
        '{"a": "\x00"}',
        '{"a": "\x01"}',
        '{"a": "x"\x7F}',
        '<!DOCTYPE html><html>\x7F</html>\n',
        '<svg xmlns="http://www.w3.org/2000/svg">\x7F</svg>\n',
        '<?xml version="1.0"?><a>\x7F</a>\n',
      ]) {
        expect(
          sniff(utf8.encode(content)),
          'application/octet-stream',
          reason: content,
        );
      }
      // JSON larger than the header is cut, so not JSON: text without a
      // DEL, binary with one.
      final big = [
        ...utf8.encode('['),
        for (var i = 0; i < 9000; i++) ...utf8.encode('"row $i", '),
        ...utf8.encode('"end"]'),
      ];
      expect(big.length, greaterThan(headerLength));
      expect(sniff(big), 'text/plain');
      expect(
        sniff([...big.sublist(0, 9), 0x7F, ...big.sublist(9)]),
        'application/octet-stream',
      );
    });

    test('CSV is told as every PHP 8.2 to 8.5 build tells it', () {
      // libmagic's is_csv.c: up to ten lines ended by a newline, each with
      // the same number of commas outside double quotes. PHP 8.2 and 8.3
      // want three lines, 8.4 two; 8.5 wants two commas.
      const csv = [
        'a,b,c\n1,2,3\n4,5,6\n',
        'a,b,c\r\n1,2,3\r\n4,5,6\r\n',
        'a,"b,x",c\n1,"2\n,y",3\n4,"say ""hi, you""",6\n',
        'a,b,c\n,,\n1,2,3\nunfinished',
        '\u{FEFF}name,city,price\nAna,Köln,3\nBo,Zürich,4\n',
      ];
      const text = [
        'a,b,c\n1,2,3\n', // two lines: text for PHP 8.2 and 8.3
        'a,b\n1,2\n3,4\n', // one comma a line: text for PHP 8.5
        'a,b,c\n1,2,3\n4,5,6', // the last line has no newline
        'a,b,c\n1,2\n4,5,6\n',
        'a;b;c\n1;2;3\n4;5;6\n',
        'a,"b\n1,2,3\n4,5,6\n', // a quote that never closes
        'just,a,line\n',
        'no commas\nat all\nhere\n',
      ];
      for (final content in csv) {
        expect(sniff(utf8.encode(content)), 'text/csv', reason: content);
      }
      for (final content in text) {
        expect(sniff(utf8.encode(content)), 'text/plain', reason: content);
      }
      final nine = List.filled(9, 'a,b,c\n').join();
      expect(
        sniff(utf8.encode('${nine}x\n')),
        'text/plain',
        reason: 'the tenth line is counted',
      );
      expect(
        sniff(utf8.encode('${nine}1,2,3\nx\n')),
        'text/csv',
        reason: 'the eleventh is not',
      );
      expect(sniff(utf16('a,b,c\r\n1,2,3\r\n4,5,6\r\n')), 'text/csv');
      // JSON first, as in libmagic; an SVG, page or XML file before CSV too.
      expect(
        sniff(utf8.encode('<svg>a,b,c\n1,2,3\n4,5,6\n</svg>')),
        'image/svg+xml',
      );
      expect(sniff(utf8.encode('[1,2,\n3,4,\n5,6,\n7]')), 'application/json');
      final upload = UploadedFile.fromBytes(
        utf8.encode(csv.first),
        name: 'data.txt',
      );
      expect(upload.extension, 'csv');
      expect(upload.hashName(), endsWith('.csv'));
    });

    test('binaries are not text', () {
      for (final MapEntry(key: name, value: bytes) in binaries.entries) {
        final type = sniff(bytes);
        expect(type, isNot(startsWith('text/')), reason: name);
        expect(type, isNot('image/svg+xml'), reason: name);
      }
      final random = Random(20261214);
      for (var i = 0; i < 50; i++) {
        final bytes = [for (var j = 0; j < 4096; j++) random.nextInt(256)];
        expect(sniff(bytes), isNot(startsWith('text/')), reason: 'run $i');
      }
    });
  });

  group('mimes:csv,txt over a request', () {
    late TestClient client;

    setUp(() async {
      final base = Directory.systemTemp.createTempSync('daravel_text_sniff');
      final app = Application.configure(basePath: base.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            api: (router) {
              router.post('/import', (request) async {
                final data = await request.validate({
                  'sheet': Rules.required().file().mimes(['csv', 'txt']),
                });
                final file = data.file('sheet');
                return {'type': file.mimeType, 'extension': file.extension};
              });
              router.post('/strings', (request) async => {'ok': true}).rules(
                const {'sheet': 'required|file|mimes:csv,txt'},
              );
              router.post('/csv', (request) async => {'ok': true}).rules(const {
                'sheet': 'required|file|mimes:csv',
              });
              router.post('/txt', (request) async => {'ok': true}).rules(const {
                'sheet': 'required|file|mimes:txt',
              });
            },
          )
          .create();
      await app.boot();
      addTearDown(() async {
        await app.shutdown();
        base.deleteSync(recursive: true);
      });
      client = TestClient(app);
    });

    Future<TestResponse> send(String path, String name, List<int> bytes) =>
        client.post(
          path,
          headers: const {'accept': 'application/json'},
          files: {'sheet': UploadedFile.fromBytes(bytes, name: name)},
        );

    test('UTF-8 over 64 KiB and Windows-1252 CSVs pass', () async {
      final uploads = {
        'cjk.csv': (cutInside('日', 2), 'csv'),
        'emoji.csv': (cutInside('😀', 3), 'csv'),
        'excel.csv': (
          cp1252('Name,City,Price\r\nJosé,München,€12\r\nA,B,C\r\n'),
          'csv',
        ),
        'excel-semicolons.csv': (
          cp1252('Name;City;Price\r\nJosé;München;€12\r\nA;B;C\r\n'),
          'txt',
        ),
      };
      for (final MapEntry(key: name, value: (bytes, extension))
          in uploads.entries) {
        (await send('/api/import', name, bytes))
          ..assertOk()
          ..assertJson({
            'type': extension == 'csv' ? 'text/csv' : 'text/plain',
            'extension': extension,
          });
        (await send('/api/strings', name, bytes)).assertOk();
        // mimes:csv alone takes a CSV and mimes:txt alone refuses it, as in
        // Laravel; a file libmagic does not call CSV is the other way round.
        (await send('/api/$extension', name, bytes)).assertOk();
        (await send(
          extension == 'csv' ? '/api/txt' : '/api/csv',
          name,
          bytes,
        )).assertStatus(422);
      }
    });

    test('binaries are refused', () async {
      final uploads = {
        'elf.csv': binaries['ELF']!,
        'setup.txt': binaries['PE (MZ)']!,
        'sheet.csv': binaries['OLE2 (doc, xls, msi)']!,
        'random.csv': [for (var i = 0; i < 2048; i++) (i * 7919) % 256],
      };
      for (final MapEntry(key: name, value: bytes) in uploads.entries) {
        (await send('/api/import', name, bytes))
          ..assertStatus(422)
          ..assertJsonValidationErrors(['sheet']);
        (await send('/api/strings', name, bytes)).assertStatus(422);
      }
    });
  });
}
