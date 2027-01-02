import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/foundation/secure_random.dart';
import 'package:daravel/src/support/request_id.dart';
import 'package:test/test.dart';

void main() {
  group('secureRandomBytes', () {
    test('of every length, never the same twice', () {
      for (final length in [0, 1, 3, 4, 5, 16, 32, 255, 256, 257, 1000]) {
        expect(secureRandomBytes(length), hasLength(length));
        final other = Uint8List(length);
        fillFromRandomSecure(other);
        if (length >= 16) {
          final one = secureRandomBytes(length);
          expect(one, isNot(secureRandomBytes(length)));
          expect(one, isNot(other));
        }
      }
    });

    test('every byte is drawn, by either source', () {
      for (final fill in <void Function(Uint8List)>[
        fillFromRandomSecure,
        if (KernelRandom.instance case final KernelRandom kernel) kernel.fill,
      ]) {
        const length = 519;
        final seen = Uint8List(length);
        // A place left at zero 40 times over: 1 in 2^320 if it is drawn.
        for (var i = 0; i < 40; i++) {
          final bytes = Uint8List(length);
          fill(bytes);
          for (var at = 0; at < length; at++) {
            seen[at] |= bytes[at];
          }
        }
        expect(seen, everyElement(isNot(0)));
      }
    });

    test('a kernel that gives less than was asked is not believed', () {
      for (final answer in [-1, 0, 15]) {
        expect(
          KernelRandom((buffer, length, flags) => answer).fill(Uint8List(16)),
          isFalse,
        );
      }
      final asked = <int>[];
      final bytes = Uint8List(600);
      expect(
        KernelRandom((buffer, length, flags) {
          asked.add(length);
          buffer.asTypedList(length).fillRange(0, length, asked.length);
          return length;
        }).fill(bytes),
        isTrue,
      );
      expect(asked, [256, 256, 88]);
      expect([bytes[0], bytes[255], bytes[256], bytes[599]], [1, 1, 2, 3]);
    });
  });

  test('the block function is ChaCha20 (RFC 8439 §2.3.2)', () {
    // The key 00:01:02:...:1f, the counter 1 and the nonce
    // 00:00:00:09:00:00:00:4a:00:00:00:00, as little-endian words.
    final key = Uint32List.fromList([
      0x03020100, 0x07060504, 0x0b0a0908, 0x0f0e0d0c, //
      0x13121110, 0x17161514, 0x1b1a1918, 0x1f1e1d1c,
    ]);
    final out = Uint32List(16);
    chaCha20Block(key, 1, 0x09000000, 0x4a000000, 0, out);
    expect(out, [
      0xe4e7f110, 0x15593bd1, 0x1fdd0f50, 0xc47120a3, //
      0xc7f4d1c7, 0x0368c033, 0x9aaa2204, 0x4e6cd4c3,
      0x466482d2, 0x09aa9f07, 0x05d7c214, 0xa2028bd9,
      0xd19c12b5, 0xb94e16de, 0xe883d0cb, 0x4e3c50a2,
    ]);
  });

  test('the block function gives the key streams of RFC 8439 A.1', () {
    String stream(String key, int counter, int lastNonceByte) {
      final bytes = Uint8List.fromList([
        for (var i = 0; i < 64; i += 2)
          int.parse(key.substring(i, i + 2), radix: 16),
      ]);
      final words = ByteData.sublistView(bytes);
      final out = Uint32List(16);
      chaCha20Block(
        Uint32List.fromList([
          for (var i = 0; i < 32; i += 4) words.getUint32(i, Endian.little),
        ]),
        counter,
        0,
        0,
        lastNonceByte << 24,
        out,
      );
      final given = ByteData(64);
      for (var i = 0; i < 16; i++) {
        given.setUint32(4 * i, out[i], Endian.little);
      }
      return [
        for (var i = 0; i < 64; i++)
          given.getUint8(i).toRadixString(16).padLeft(2, '0'),
      ].join();
    }

    final zero = '00' * 32;
    final vectors = [
      (
        (zero, 0, 0),
        '76b8e0ada0f13d90405d6ae55386bd28bdd219b8a08ded1aa836efcc8b770dc7'
            'da41597c5157488d7724e03fb8d84a376a43b8f41518a11cc387b669b2ee6586',
      ),
      (
        (zero, 1, 0),
        '9f07e7be5551387a98ba977c732d080dcb0f29a048e3656912c6533e32ee7aed'
            '29b721769ce64e43d57133b074d839d531ed1f28510afb45ace10a1f4b794d6f',
      ),
      (
        ('${'00' * 31}01', 1, 0),
        '3aeb5224ecf849929b9d828db1ced4dd832025e8018b8160b82284f3c949aa5a'
            '8eca00bbb4a73bdad192b5c42f73f2fd4e273644c8b36125a64addeb006c13a0',
      ),
      (
        ('00ff${'00' * 30}', 2, 0),
        '72d54dfbf12ec44b362692df94137f328fea8da73990265ec1bbbea1ae9af0ca'
            '13b25aa26cb4a648cb9b9d1be65b2c0924a66c54d545ec1b7374f4872e99f096',
      ),
      (
        (zero, 0, 2),
        'c2c64d378cd536374ae204b9ef933fcd1a8b2288b3dfa49672ab765b54ee27c7'
            '8a970e0e955c14f3a88e741b97c286f75f8fc299e8148362fa198a39531bed6d',
      ),
    ];
    for (final ((key, counter, nonce), expected) in vectors) {
      expect(stream(key, counter, nonce), expected);
    }
  });

  test('IdRandom names things only: nothing that proves something uses it', () {
    // Who may draw from it, and who may call what draws from it. A session
    // id, a token, a CSRF token, a nonce, an initialisation vector, a key or
    // a password reset is never on this list: those take secureRandomBytes
    // or Random.secure().
    const allowed = {
      'IdRandom': {
        'daravel/lib/src/foundation/secure_random.dart',
        'daravel/lib/src/support/request_id.dart',
        'daravel/lib/src/support/trace_context.dart',
      },
      'chaCha20Block': {'daravel/lib/src/foundation/secure_random.dart'},
      'RequestId.generate(': {
        'daravel/lib/src/http/server_engine.dart',
        'daravel/lib/src/http/transport_serving.dart',
      },
      '_newSpanId(': {'daravel/lib/src/support/trace_context.dart'},
    };
    final packages = Directory.current.parent;
    final found = {for (final name in allowed.keys) name: <String>{}};
    for (final package in packages.listSync().whereType<Directory>()) {
      for (final part in ['lib', 'bin']) {
        final directory = Directory('${package.path}/$part');
        if (!directory.existsSync()) {
          continue;
        }
        for (final file in directory.listSync(recursive: true)) {
          if (file is! File || !file.path.endsWith('.dart')) {
            continue;
          }
          final path = file.path
              .substring(packages.path.length + 1)
              .replaceAll(r'\', '/');
          for (final line in file.readAsLinesSync()) {
            if (line.trimLeft().startsWith('//')) {
              continue;
            }
            for (final name in allowed.keys) {
              if (line.contains(name)) {
                found[name]!.add(path);
              }
            }
          }
        }
      }
    }
    // Equal, not a subset: it also shows that the search finds them.
    expect(found, allowed);
  });

  test('ids do not repeat, across refills too', () {
    final seen = <String>{};
    for (var i = 0; i < 100000; i++) {
      final id = RequestId.generate();
      if (i < 100) {
        expect(id, matches(RegExp(r'^[0-9a-f]{24}$')));
        expect(RequestId.isValid(id), isTrue);
      }
      expect(seen.add(id), isTrue, reason: 'id $i came before: $id');
    }
  });

  test('every bit of a word is set about half of the time', () {
    const draws = 40000;
    final ones = List<int>.filled(32, 0);
    for (var i = 0; i < draws; i++) {
      final word = IdRandom.instance.nextWord();
      for (var bit = 0; bit < 32; bit++) {
        ones[bit] += (word >> bit) & 1;
      }
    }
    // Six standard deviations: once in half a billion runs by chance.
    for (final count in ones) {
      expect(count, closeTo(draws / 2, 600));
    }
  });

  test('an id is its words as hex, each in eight digits', () {
    final ids = IdRandom.from(Random(38));
    final words = IdRandom.from(Random(38));
    final digits = <String>{};
    for (var i = 0; i < 2000; i++) {
      final id = ids.hex(3);
      expect(
        id,
        [
          for (var i = 0; i < 3; i++)
            words.nextWord().toRadixString(16).padLeft(8, '0'),
        ].join(),
      );
      // Each digit in each place.
      for (var at = 0; at < id.length; at++) {
        digits.add('$at ${id[at]}');
      }
    }
    expect(digits, hasLength(24 * 16));
    expect(ids.hex(0), '');
    expect(ids.hex(1), hasLength(8));
    expect(ids.hex(5), matches(RegExp(r'^[0-9a-f]{40}$')));
  });

  test('random bytes have the length asked for, and no byte left at zero', () {
    for (final length in [0, 1, 3, 4, 5, 12, 16, 31]) {
      final merged = Uint8List(length);
      for (var i = 0; i < 64; i++) {
        final bytes = secureRandomBytes(length);
        expect(bytes, hasLength(length));
        for (var at = 0; at < length; at++) {
          merged[at] |= bytes[at];
        }
      }
      expect(merged, everyElement(0xff));
    }
  });

  test('ids wait for a key: a source that fails gives none of its own', () {
    // It gives four of the eight words, then fails; later it works.
    final source = _Failing(failures: 3, after: 4);
    final ids = IdRandom.from(source);
    for (var i = 0; i < 3; i++) {
      expect(ids.nextWord, throwsUnsupportedError);
    }
    // The words 8 to 10 of the block of a key that is all zeroes
    // (RFC 8439, A.1, test vector 1).
    expect(ids.hex(3), isNot('7c5941da8d4857513fe02477'));
    expect(source.words, 8, reason: 'the key is drawn whole, once');
  });
}

/// Fails [failures] times, each time after [after] words.
final class _Failing implements Random {
  _Failing({required this.failures, required this.after});

  int failures;
  final int after;
  int words = 0;

  @override
  int nextInt(int max) {
    if (failures > 0 && words == after) {
      failures--;
      words = 0;
      throw UnsupportedError('No source of random numbers.');
    }
    words++;
    return 0x01020304 * words;
  }

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}
