import 'dart:convert';

import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// Vectors written by PHP 8.4's `serialize()`.
void main() {
  group('PHP serialize()', () {
    final vectors = <(Object?, String)>[
      (null, 'N;'),
      (true, 'b:1;'),
      (false, 'b:0;'),
      (42, 'i:42;'),
      (-7, 'i:-7;'),
      (0.1, 'd:0.1;'),
      (1.0, 'd:1;'),
      (1e21, 'd:1.0E+21;'),
      ('héllo "x"', 's:10:"héllo "x"";'),
      ([1, 'a', null], 'a:3:{i:0;i:1;i:1;s:1:"a";i:2;N;}'),
      (
        {
          'a': 1,
          'b': {'c': true},
        },
        'a:2:{s:1:"a";i:1;s:1:"b";a:1:{s:1:"c";b:1;}}',
      ),
      ({3: 'x', 5: 'y'}, 'a:2:{i:3;s:1:"x";i:5;s:1:"y";}'),
      (<Object?>[], 'a:0:{}'),
    ];

    test('encodes as PHP does', () {
      for (final (value, php) in vectors) {
        expect(PhpSerializer.encode(value), php, reason: '$value');
      }
    });

    test('decodes what PHP wrote', () {
      for (final (value, php) in vectors) {
        final decoded = PhpSerializer.decode(php);
        expect(
          decoded,
          value is Map
              ? {for (final e in value.entries) '${e.key}': e.value}
              : value,
          reason: php,
        );
      }
    });

    test('objects become maps of their properties; enums their names', () {
      expect(
        PhpSerializer.decode(
          'O:3:"Foo":3:{s:8:"\u0000Foo\u0000bar";i:1;s:6:"\u0000*\u0000baz";'
          's:2:"é";s:3:"qux";a:2:{i:0;i:1;i:1;i:2;}}',
        ),
        {
          'bar': 1,
          'baz': 'é',
          'qux': [1, 2],
        },
      );
      expect(PhpSerializer.decode('O:8:"stdClass":1:{s:1:"a";i:1;}'), {'a': 1});
      expect(PhpSerializer.decode('E:11:"Suit:Hearts";'), 'Suit:Hearts');
    });

    test('refuses what is not serialize() output', () {
      for (final bad in ['s:5:"ab";', 'i:x;', 'a:1:{i:0;}', 'N;N;', 'r:1;']) {
        expect(
          () => PhpSerializer.decode(bad),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('a text alone is read by its length in bytes', () {
      for (final text in [
        '',
        'a',
        '";',
        's:1:"a";',
        'a:1:{s:4:"name";s:5:"Désa";}',
        '€' * 40,
        '\u{1F600}',
        'x' * 100000,
      ]) {
        final php = PhpSerializer.encode(text);
        expect(php, 's:${utf8.encode(text).length}:"$text";');
        expect(PhpSerializer.decode(php), text);
        expect(RedisStore.decode(php), text);
      }
      for (final bad in [
        's:',
        's:"";',
        's::"";',
        's:0:"',
        's:0:";',
        's:0:"";"',
        's:1:"é";',
        's:3:"é";',
        's:-1:"";',
        's:1:"a"',
        's:1:"a";s:1:"b";',
        's:2:"a";',
        's:99999999999999999999:"a";',
      ]) {
        expect(
          () => PhpSerializer.decode(bad),
          throwsFormatException,
          reason: bad,
        );
        // A text of someone else's, as it is.
        expect(RedisStore.decode(bad), bad);
      }
    });

    test('numbers as they are, and what only looks like one as text', () {
      for (final (raw, value) in <(String, Object?)>[
        ('0', 0),
        ('7', 7),
        ('-7', -7),
        ('999999999999999', 999999999999999),
        ('9007199254740993', 9007199254740993),
        ('1.5', 1.5),
        ('007', '007'),
        ('00', '00'),
        ('', ''),
        ('1a', '1a'),
        ('+1', '+1'),
        ('N', 'N'),
        ('N;', null),
        ('N;x', 'N;x'),
        ('C:3:"Foo":0:{}', 'C:3:"Foo":0:{}'),
      ]) {
        final decoded = RedisStore.decode(raw);
        expect(decoded, value, reason: raw);
        expect(decoded.runtimeType, value.runtimeType, reason: raw);
      }
    });

    test('values that are not JSON go through toJson()', () {
      expect(
        PhpSerializer.encode({'at': _Stamp()}),
        'a:1:{s:2:"at";a:1:{s:1:"t";i:1;}}',
      );
    });
  });

  group('RedisStore values', () {
    final php = RedisStore(
      RedisClient(const RedisConnectionConfig()),
      serializer: RedisSerializer.php,
    );
    final json = RedisStore(RedisClient(const RedisConnectionConfig()));

    test('numbers stay numbers, so INCRBY and Laravel read them', () {
      for (final store in [php, json]) {
        expect(store.encode(5), '5');
        expect(store.encode(0.5), '0.5');
      }
    });

    test('the rest as JSON or serialize(); both are read', () {
      expect(json.encode('hi'), '"hi"');
      expect(php.encode('hi'), 's:2:"hi";');
      expect(php.encode([1]), 'a:1:{i:0;i:1;}');
      for (final raw in ['"hi"', 's:2:"hi";']) {
        expect(RedisStore.decode(raw), 'hi');
      }
      expect(RedisStore.decode('a:1:{i:0;i:1;}'), [1]);
      expect(RedisStore.decode('12'), 12);
      // Neither: the raw text.
      expect(RedisStore.decode('a:b'), 'a:b');
      expect(RedisStore.decode('plain'), 'plain');
    });
  });
}

final class _Stamp {
  Map<String, Object?> toJson() => {'t': 1};
}
