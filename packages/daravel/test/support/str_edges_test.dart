import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'growth.dart';

// Expected values are Laravel 12's, captured with PHP 8.3, unless a test
// says otherwise.
void main() {
  group('trimChars', () {
    test('takes each character for itself', () {
      expect(Str.trimChars('abc-xyz', 'a-z'), 'bc-xy');
      expect(Str.trimChars('^]x[^', r']^['), 'x');
      expect(Str.trimChars(r'\path\', r'\'), 'path');
      expect(Str.trimChars('--', '-'), '');
      expect(Str.trimChars('', '-'), '');
      expect(Str.trimChars('-x-', ''), '-x-');
    });

    test('keeps and removes characters whole', () {
      // The two share their first UTF-16 code unit.
      expect(Str.trimChars('😀x😀', '😀'), 'x');
      expect(Str.trimChars('😁x😁', '😀'), '😁x😁');
    });

    test('is linear in a run that does not end the value', () async {
      await expectLinear(320000, (n) {
        final value = '/x${'/' * n}y';
        return () => Str.trimChars(value, '/');
      });
    });
  });

  test('slug takes each character of the separator for itself', () {
    expect(Str.slug('hello!@#', separator: '!-~'), 'hello!-~at');
    expect(Str.slug('A+B c', separator: '+-9'), 'a+-9b+-9c');
    expect(Str.slug('one two', separator: '.'), 'one.two');
    expect(Str.slug('a_b-c', separator: '_'), 'a_b_c');
  });

  group('no emoji is cut in half', () {
    test('limit', () {
      expect(Str.limit('ab😀cd', 3), 'ab...');
      expect(Str.limit('ab😀cd', 4), 'ab😀...');
      expect(Str.limit('😀', 1), '...');
      expect(Str.limit('abc', 0), '...');
    });

    test('mask', () {
      expect(Str.mask('a😀b😀c', '*', 1, 2), 'a**😀c');
      expect(Str.mask('a😀b😀c', '*', -2), 'a😀b**');
      expect(Str.mask('secret', '😀', 2), 'se😀😀😀😀');
      expect(Str.mask('abc', '*', 1, -1), 'a*c');
      expect(Str.mask('abc', '*', 5), 'abc');
      expect(Str.mask('abcdef', '*', -9, 2), '**cdef');
    });

    test('padLeft, padRight and padBoth', () {
      expect(Str.padLeft('😀', 3, 'ab'), 'ab😀');
      expect(Str.padRight('x', 4, '😀-'), 'x😀-😀');
      expect(Str.padBoth('😀', 4, '_'), '_😀__');
    });
  });

  test('words keeps none for a count below 1', () {
    // Laravel answers a warning here.
    expect(Str.words('a b c', 0), '...');
    expect(Str.words('a b c', -1), '...');
    expect(Str.words('', 0), '');
    expect(Str.words('a b c', 2), 'a b...');
  });
}
