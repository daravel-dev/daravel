@Tags(['security'])
library;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  test('header names accept exactly the original ASCII token alphabet', () {
    final token = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$");
    for (var unit = 0; unit < 128; unit++) {
      final char = String.fromCharCode(unit);
      final name = 'X-${char}7';
      final headers = Headers();
      if (token.hasMatch(name)) {
        headers.set(name, 'first');
        headers.add(name.toLowerCase(), 'second');
        expect(headers.names, [name.toLowerCase()]);
        expect(headers.all(name), ['first', 'second']);
      } else {
        expect(
          () => headers.set(name, 'value'),
          throwsArgumentError,
          reason: 'ASCII $unit',
        );
        expect(
          () => headers.add(name, 'value'),
          throwsArgumentError,
          reason: 'ASCII $unit',
        );
        expect(headers.isEmpty, isTrue);
      }
    }
  });

  test('invalid names fail before lowercasing or changing stored values', () {
    final headers = Headers({'k': 'original'});
    for (final name in [
      '',
      ' bad',
      'bad\n',
      '\u0080',
      'É',
      'K',
      '字',
      '📦',
      '\uD800',
    ]) {
      expect(
        () => headers.set(name, 'new'),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'name')
              .having((e) => e.invalidValue, 'invalidValue', name),
        ),
      );
      expect(() => headers.add(name, 'new'), throwsArgumentError);
    }
    expect(headers.names, ['k']);
    expect(headers.all('K'), ['original']);
  });
}
