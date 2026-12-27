import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// JSON that comes from outside by another way than the body of a request:
/// in a token, a cookie, a cursor, a field, a file.
void main() {
  Object? outcome(Object? Function() decode) {
    try {
      return jsonEncode(decode());
    } on FormatException catch (error) {
      return error.toString();
    } on JsonUnsupportedObjectError {
      return 'a number that JSON cannot write';
    }
  }

  group('decodeUntrustedJson', () {
    test('gives what jsonDecode gives, and its FormatException', () {
      final large = {for (var i = 0; i < 5000; i++) 'key $i': 'é \u{1f600} $i'};
      for (final text in [
        '{}', '[1,2.5,-3e2,true,false,null,"a\\n\\u00e9"]', '"a"', '7', '', //
        ' {"a":{"b":[{}]}} ',
        '{"a":1,"a":2}',
        '{"a":1',
        '[1,]',
        'nope',
        '1e999',
        '\ufeff{}', '"\u{1f600}"', jsonEncode(large), '${jsonEncode(large)}x',
      ]) {
        expect(
          outcome(() => decodeUntrustedJsonText(text)),
          outcome(() => jsonDecode(text)),
        );
        final bytes = utf8.encode(text);
        final expected = outcome(() => jsonDecode(utf8.decode(bytes)));
        expect(outcome(() => decodeUntrustedJson(bytes)), expected);
        expect(outcome(() => decodeUntrustedJson([...bytes])), expected);
      }
      expect(
        () => decodeUntrustedJson(Uint8List.fromList([0x22, 0xFF, 0x22])),
        throwsFormatException,
      );
    });

    test('reads half of a surrogate pair in a text, as jsonDecode does', () {
      final large = jsonEncode({for (var i = 0; i < 5000; i++) '$i': i});
      for (final lone in ['\ud800', '\udc00', '\udc00\ud800']) {
        for (final text in [
          '"$lone"',
          '{"$lone":"a$lone\u{1f600}"}',
          '"\\$lone"',
          large.replaceFirst('"7"', '"$lone"'),
          '$large$lone',
        ]) {
          expect(
            outcome(() => decodeUntrustedJsonText(text)),
            outcome(() => jsonDecode(text)),
          );
        }
      }
    });
  });
}
