import 'dart:convert';

import 'package:daravel_native/src/core/transport.dart';
import 'package:test/test.dart';

/// The target of a request as the core's transport reads it. What a client
/// gets is in packages/daravel/test/http/host_and_length_socket_test.dart.
void main() {
  test('a backslash is refused before the query and kept in it', () {
    for (final target in [
      r'/a\b',
      r'/\a',
      r'//a\b',
      r'http://a\b',
      r'\',
      r'/a\?b',
    ]) {
      expect(() => coreTarget(target), throwsFormatException, reason: target);
    }
    expect(coreTarget(r'/a?b=c\d').path, '/a');
    expect(coreTarget(r'/a?b=c\d').queryParameters, {'b': r'c\d'});
    expect(coreTarget('/a%5Cb').path, '/a%5Cb');
  });

  test('bytes past ASCII are percent-encoded, each as it came', () {
    // The core gives the target a character a byte.
    final raw = String.fromCharCodes(utf8.encode('/é?z=€'));
    expect('${coreTarget(raw)}', '/%C3%A9?z=%E2%82%AC');
    expect(coreTarget(raw).queryParameters, {'z': '€'});
    expect('${coreTarget('/${String.fromCharCode(0xe9)}')}', '/%E9');
    expect('${coreTarget('/%C3%83%C2%A9')}', '/%C3%83%C2%A9');
  });

  test('two slashes at the start are a path', () {
    expect(coreTarget('//x/y').path, '//x/y');
    expect(coreTarget('//x/y').hasAuthority, isFalse);
  });
}
