import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:test/test.dart';

/// A text is written from its bytes, eight at a time where none needs an
/// escape. What comes out is what the value of the cell gives.
final class Texted extends Model {
  static final ModelDefinition<Texted> definition = ModelDefinition<Texted>(
    table: 'texted',
    factory: Texted.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Texted> get modelDefinition => definition;
}

String sent(Object? body) {
  try {
    return utf8.decode((Response.json(body).body as BytesBody).bytes);
  } on Object catch (error) {
    return 'throws ${error.runtimeType}';
  }
}

/// [text] behind [before] letters and before nine more, which are no part of
/// it.
List<Texted> hydrated(List<int> text, int before) {
  final end = before + text.length;
  final bytes = Uint8List(end + 9)
    ..fillRange(0, end + 9, 0x78)
    ..setAll(before, text);
  return Texted.definition.hydrateAll(
    ResultBuffer(
      ColumnTable(['text'], Uint8List.fromList([CellKind.text])),
      1,
      bytes,
      Int32List.fromList([before, end]),
    ),
  );
}

void same(List<int> text, [int before = 0]) {
  final models = hydrated(text, before);
  final written = sent(models);
  final value = sent([for (final model in models) model.toJson()]);
  if (written != value) {
    fail('$text: $written, by its value $value');
  }
}

void main() {
  test('plain texts of every length, at every place', () {
    for (var length = 0; length <= 40; length++) {
      final text = [for (var i = 0; i < length; i++) 0x61 + i % 26];
      for (var before = 0; before < 9; before++) {
        expect(
          sent(hydrated(text, before)),
          '[{"text":"${ascii.decode(text)}"}]',
        );
      }
    }
  });

  test('every byte at every position', () {
    for (final fill in [0x20, 0x61, 0x7F]) {
      for (var at = 0; at < 18; at++) {
        for (var byte = 0; byte < 256; byte++) {
          same(List.filled(18, fill)..[at] = byte);
        }
      }
    }
    // Written out, not by the other path.
    expect(
      sent(hydrated(ascii.encode('0123456"\\\n\x00 !#[]~\x7F'), 3)),
      r'[{"text":"0123456\"\\\n\u0000 !#[]~'
      '\x7F"}]',
    );
  });

  test('random texts of characters and of bytes', () {
    final random = Random(38);
    const some = [
      'a',
      'é',
      '€',
      '😀',
      '"',
      '\\',
      '\n',
      '\u2028',
      '\uFEFF',
      '/',
    ];
    for (var round = 0; round < 20000; round++) {
      final text = <int>[];
      for (var left = random.nextInt(6); left > 0; left--) {
        text
          ..addAll(List.filled(random.nextInt(17), 0x20 + random.nextInt(2)))
          ..addAll(utf8.encode(some[random.nextInt(some.length)]));
      }
      if (text.isNotEmpty && random.nextInt(4) == 0) {
        text[random.nextInt(text.length)] = random.nextInt(256);
      }
      same(text, random.nextInt(9));
    }
  });

  test('results of one model whose columns are of other kinds', () {
    // What was worked out for the first is not what the second needs.
    final number = Texted.definition.hydrateAll(
      ResultBuffer(
        ColumnTable(['text'], Uint8List.fromList([CellKind.int64Le])),
        1,
        Uint8List.fromList([7, 0, 0, 0, 0, 0, 0, 0]),
        Int32List.fromList([0, 8]),
      ),
    );
    final text = hydrated(ascii.encode('seven'), 0);
    expect(
      sent([...text, ...number, ...text]),
      '[{"text":"seven"},{"text":7},{"text":"seven"}]',
    );
  });
}
