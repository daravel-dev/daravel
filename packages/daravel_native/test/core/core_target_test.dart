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

  test('a dot segment is refused before the query and kept in it', () {
    for (final target in [
      '/a/../b',
      '/a/./b',
      '/a/..',
      '/a/.',
      '/..',
      '/.',
      '..',
      '//../a',
      '/a/%2e%2E/b',
      '/a/.%2e/b',
      '/a/%2E',
      '/a/..?b=c',
      '/a/..#b',
      'http://a/b/../c',
      'http://a/%2e%2e',
    ]) {
      expect(() => coreTarget(target), throwsFormatException, reason: target);
    }
    for (final (target, path) in [
      ('/a?b=/../c', '/a'),
      ('/...', '/...'),
      ('/.well-known/a', '/.well-known/a'),
      ('/a../b', '/a../b'),
      ('/..a', '/..a'),
      ('/%2e%2e%2e', '/...'),
      ('/a/..%2Fb', '/a/..%2Fb'),
      ('/a/%252e%252e/b', '/a/%252e%252e/b'),
      ('http://a.b/c', '/c'),
    ]) {
      expect(coreTarget(target).path, path, reason: target);
    }
  });

  test('two slashes at the start are a path', () {
    expect(coreTarget('//x/y').path, '//x/y');
    expect(coreTarget('//x/y').hasAuthority, isFalse);
  });
}
