import 'dart:async';
import 'dart:io';

import 'package:daravel/src/http/unzipped.dart';
import 'package:test/test.dart';

/// What comes of a gzip body, in whatever pieces it comes.
void main() {
  /// The text of [chunks], or null where they are told to be cut short.
  Future<String?> unzip(Iterable<List<int>> chunks) async {
    final text = <int>[];
    try {
      await Stream<List<int>>.eventTransformed(
        Stream.fromIterable(chunks),
        Unzipped.new,
      ).forEach(text.addAll);
    } on HttpException {
      return null;
    }
    return String.fromCharCodes(text);
  }

  /// [body] in one piece, in two with the cut at every place, and byte by
  /// byte, with pieces of nothing between.
  Iterable<(String, List<List<int>>)> pieces(List<int> body) => [
    ('whole', [body]),
    for (var at = 1; at < body.length; at++)
      ('cut at $at', [body.sublist(0, at), body.sublist(at)]),
    (
      'byte by byte',
      [
        for (final byte in body) ...[
          [byte],
          <int>[],
        ],
      ],
    ),
  ];

  List<int> header(int flags) => [31, 139, 8, flags, 0, 0, 0, 0, 0, 3];
  final zipped = gzip.encode('a report'.codeUnits);

  for (final (what, body, text) in [
    ('one part', zipped, 'a report'),
    ('two parts', [...zipped, ...zipped], 'a reporta report'),
    (
      'an empty part between others',
      [...zipped, ...gzip.encode(const []), ...zipped],
      'a reporta report',
    ),
    ('a part of nothing', gzip.encode(const []), ''),
    (
      'an extra field',
      [...header(4), 2, 0, 1, 1, ...zipped.skip(10)],
      'a report',
    ),
    ('a cut in the data', zipped.sublist(0, 14), null),
    ('a cut in the length', zipped.sublist(0, zipped.length - 1), null),
    // Ten bytes are missing, as many as a header has. The last four are the
    // length of what came out, so only the flags tell of the field.
    ('a cut in an extra field', [...header(4), 14, 0, 0, 0, 0, 0], null),
    (
      'a cut in the extra field of a second part',
      [...zipped, ...header(4), 10, 0],
      null,
    ),
  ]) {
    test('$what is told in whatever pieces it comes', () async {
      for (final (how, chunks) in pieces(body)) {
        expect(await unzip(chunks), text, reason: how);
      }
    });
  }

  test(
    'a part behind one that fills the buffer of the filter is told',
    () async {
      final full = 'x' * (1 << 16);
      expect(
        await unzip([
          [...gzip.encode(full.codeUnits), ...zipped],
        ]),
        '${full}a report',
      );
    },
  );

  for (final (what, body) in [
    ('one part', zipped),
    ('a part of nothing', gzip.encode(const [])),
    ('two parts, one of nothing', [...zipped, ...gzip.encode(const [])]),
  ]) {
    test('what is no part behind $what is an error', () async {
      final rest = 'Fatal error: out of memory'.codeUnits;
      for (final (how, chunks) in pieces([...body, ...rest])) {
        await expectLater(
          unzip(chunks).then((text) => text ?? (throw const FormatException())),
          throwsFormatException,
          reason: how,
        );
      }
    });
  }

  test('nothing at all is no body', () async {
    expect(await unzip(const []), '');
    expect(await unzip(const [[]]), '');
  });
}
