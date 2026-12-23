@Tags(['security'])
library;

import 'dart:async';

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

  // What the framework sets by itself goes in unchecked; these come from an
  // application, by an argument or an option, and never may.
  group('a value of the application beside those of the framework', () {
    final ways = <String, FutureOr<Response> Function(String value)>{
      'the type of bytes': (value) =>
          Response.bytes(const [], contentType: value),
      'the type of a download': (value) =>
          Response.downloadBytes(const [], name: 'a', contentType: value),
      'the type of a stream': (value) =>
          Response.stream(const Stream.empty(), contentType: value),
      for (final MapEntry(key: name, value: make) in {
        'referrerPolicy': (String value) =>
            SecurityHeadersMiddleware(referrerPolicy: value),
        'frameOptions': (String value) =>
            SecurityHeadersMiddleware(frameOptions: value),
      }.entries)
        name: (value) =>
            make(value)
                .handle(Request.fake(), (_) async => Response.html('<p>')),
    };
    for (final MapEntry(key: what, value: way) in ways.entries) {
      test('$what is checked', () async {
        for (final bad in ['a\r\nx-evil: 1', 'a\nb', 'a\rb', 'a\x00b']) {
          await expectLater(() async => way(bad), throwsArgumentError);
        }
        await way('no-referrer');
      });
    }
  });
}
