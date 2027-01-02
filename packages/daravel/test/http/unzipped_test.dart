import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/http/unzipped.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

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

  byChance(
    'parts by chance: whole, cut short, and with something behind '
    'them',
    300,
    (r) async {
      List<int> data() => switch (r.nextInt(6)) {
        0 => const [],
        // What the reader itself puts behind a body.
        1 => 'x'.codeUnits,
        2 => List.filled(r.nextInt(3000), 65),
        3 => [for (var i = r.nextInt(4); i >= 0; i--) ...header(0).take(3)],
        _ => [for (var i = r.nextInt(300); i > 0; i--) r.nextInt(256)],
      };
      Iterable<List<int>> inPieces(List<int> body) sync* {
        final most = oneOf(r, [1, 4, 40, body.length]);
        for (var at = 0, to = 0; at < body.length; at = to) {
          to = min(at + 1 + r.nextInt(most), body.length);
          yield body.sublist(at, to);
        }
      }

      final parts = [for (var i = r.nextInt(4); i >= 0; i--) data()];
      final body = <int>[];
      final ends = <int>{};
      for (final part in parts) {
        body.addAll(gzip.encode(part));
        ends.add(body.length);
      }
      expect(
        await unzip(inPieces(body)),
        String.fromCharCodes(parts.expand((part) => part)),
      );
      final end = 1 + r.nextInt(body.length);
      if (!ends.contains(end)) {
        expect(await unzip(inPieces(body.sublist(0, end))), isNull);
      }
      // No byte of it can begin a part. Zeros alone, which fill up a block for
      // gunzip, may pass behind a part of nothing: nothing of the body is lost.
      final behind = [for (var i = r.nextInt(30); i >= 0; i--) r.nextInt(31)];
      if (behind.every((byte) => byte == 0)) behind.add(1);
      final read = unzip(inPieces([...body, ...behind]));
      expect(
        await read.onError<FormatException>((_, _) => null),
        isNull,
        reason: 'with $behind behind it',
      );
    },
  );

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
    // Ten bytes are missing here too, and the last four are the length of the
    // first part.
    (
      'a cut in the extra field of a second part that holds a number',
      [...zipped, ...header(4), 14, 0, 8, 0, 0, 0],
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

  test('one piece makes one, whatever its data looks like', () async {
    // Stored as it is: each three bytes look like the begin of a part.
    final data = [for (var i = 0; i < 20000; i++) ...header(0).take(3)];
    final body = GZipCodec(level: 0).encode(data);
    final given = <List<int>>[];
    await Stream<List<int>>.eventTransformed(
      Stream.value(body),
      Unzipped.new,
    ).forEach(given.add);
    expect(given.expand((piece) => piece), data);
    expect(given, hasLength(1));
  });

  test('what a small piece becomes is not held until all of it is '
      'there', () async {
    final body = gzip.encode(Uint8List(20 << 20));
    final given = <int>[];
    await Stream<List<int>>.eventTransformed(
      Stream.value(body),
      Unzipped.new,
    ).forEach((piece) => given.add(piece.length));
    expect(given.reduce((a, b) => a + b), 20 << 20);
    expect(given.reduce(max), lessThanOrEqualTo(1 << 18));
  });

  test('nothing at all is no body', () async {
    expect(await unzip(const []), '');
    expect(await unzip(const [[]]), '');
  });
}
