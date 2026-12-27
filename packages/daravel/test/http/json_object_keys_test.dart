import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The keys of the objects in a JSON body are looked at before they are read
/// into maps: no ordinary ones are refused, and what comes out is what
/// `jsonDecode` gives.
void main() {
  Request post(String json) => Request.fake(
    method: 'POST',
    path: '/',
    body: json,
    headers: const {'content-type': 'application/json'},
  );

  String object(Iterable<String> keys) =>
      '{${[for (final (i, key) in keys.indexed) '${jsonEncode(key)}:$i'].join(',')}}';

  group('a body gives what jsonDecode gives', () {
    /// Compared in the order of the keys, too.
    Future<void> same(String json) async {
      final body = await post(json).body();
      final expected = jsonDecode(json) as Object?;
      expect(body.runtimeType, expected.runtimeType);
      // Without `equals`, which takes minutes for 100,000 keys.
      expect(jsonEncode(body) == jsonEncode(expected), isTrue);
    }

    final random = Random(1341);
    String hex(int digits) =>
        [for (var i = 0; i < digits; i++) random.nextInt(16).toRadixString(16)]
            .join();
    final kinds = <String, String Function(int i)>{
      'numbers': (i) => '$i',
      'numbers of one length': (i) => '$i'.padLeft(9, '0'),
      'multiples of 4096': (i) => '${i * 4096}',
      'random letters': (i) => String.fromCharCodes([
        for (var n = 0; n < 8; n++) 97 + random.nextInt(26),
      ]),
      'random UUIDs': (i) =>
          '${hex(8)}-${hex(4)}-4${hex(3)}-a${hex(3)}-${hex(12)}',
      'UUIDs that count': (i) =>
          '00000000-0000-7000-8000-${i.toRadixString(16).padLeft(12, '0')}',
      'a long beginning': (i) => '${'prefix-' * 10}$i',
      'a long end': (i) => '$i${'-suffix' * 10}',
      'addresses': (i) => 'user$i@example.com',
      'paths': (i) => 'rows.${i ~/ 100}.columns.${i % 100}',
      'words': (i) => [
        for (var n = i + 1; n > 0; n ~/= 20)
          const [
            'ba',
            'ke',
            'ti',
            'mo',
            'nu',
            'sa',
            'ri',
            'do',
            'la',
            'pe',
            'gi',
            'fo',
            'hu',
            'ja',
            'wi',
            'ce',
            'ro',
            'ya',
            'ne',
            'su',
          ][n % 20], //
      ].join(),
      'Chinese characters': (i) =>
          String.fromCharCodes([0x4E00 + i % 20000, 0x5E00 + i ~/ 20000]),
      'minutes': (i) =>
          DateTime.utc(2026).add(Duration(minutes: i)).toIso8601String(),
    };
    for (final MapEntry(key: what, value: name) in kinds.entries) {
      test('an object with 65 to 100,000 $what', () async {
        final keys = [for (var i = 0; i < 100000; i++) name(i)];
        for (final count in [65, 1000, 1500, 5000, 100000]) {
          final json = object(keys.take(count));
          await same(json);
          // By `jsonDecode`, after a look at the keys.
          await same('[1e2,$json]');
        }
      });
    }

    test('an object with its keys twice, the last of each counts', () async {
      final keys = [for (var i = 0; i < 20000; i++) 'key $i'];
      for (final count in [30, 1000, 20000]) {
        final json = object([...keys.take(count), ...keys.take(count)]);
        await same(json);
        await same('[1e2,$json]');
        expect((await post(json).all())['key 7'], count + 7);
      }
    });

    test('an object with one key 100,000 times', () async {
      for (final others in [0, 40, 2000]) {
        final json = object([
          for (var i = 0; i < others; i++) 'other $i',
          for (var i = 0; i < 100000; i++) 'name',
        ]);
        await same(json);
        await same('[1e2,$json]');
      }
    });

    test('rows of many columns', () async {
      for (final columns in [40, 100, 300]) {
        final row = object([for (var i = 0; i < columns; i++) 'column_$i']);
        final json = '[${List.filled(1000000 ~/ row.length, row).join(',')}]';
        await same(json);
        await same(json.replaceFirst(']', ',1e2]', json.length - 1));
      }
    });
  });
}
