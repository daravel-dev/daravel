import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `encryptStringSync` and `decryptStringSync` are the same work as the
/// methods that give a future, done before they return.
void main() {
  final key = [for (var i = 1; i <= 32; i++) i];
  final other = [for (var i = 2; i <= 33; i++) i];

  for (final cipher in EncryptionCipher.values) {
    test('${cipher.name}: both ways read each other', () async {
      final encrypter = Encrypter(key, cipher: cipher);
      for (final length in [0, 1, 15, 16, 17, 255, 20000]) {
        final text = 'é' * length;
        final payload = encrypter.encryptStringSync(text);
        expect(await encrypter.decryptString(payload), text);
        expect(
          encrypter.decryptStringSync(await encrypter.encryptString(text)),
          text,
        );
      }
      expect(
        encrypter.encryptStringSync('a'),
        isNot(encrypter.encryptStringSync('a')),
      );
    });

    test('${cipher.name}: a previous key, a wrong key, a changed text', () {
      final payload = Encrypter(other, cipher: cipher).encryptStringSync('x');
      final rotated = Encrypter(key, previousKeys: [other], cipher: cipher);
      expect(rotated.hasPreviousKeys, isTrue);
      expect(rotated.decryptStringSync(payload), 'x');
      final alone = Encrypter(key, cipher: cipher);
      expect(alone.hasPreviousKeys, isFalse);
      for (final wrong in [payload, 'plain', '', payload.substring(4)]) {
        expect(
          () => alone.decryptStringSync(wrong),
          throwsA(isA<DecryptException>()),
        );
      }
    });
  }

  test('nothing else runs meanwhile', () async {
    final order = <String>[];
    scheduleMicrotask(() => order.add('microtask'));
    final encrypter = Encrypter(key);
    order.add(encrypter.decryptStringSync(encrypter.encryptStringSync('now')));
    expect(order, ['now']);
    await Future<void>.delayed(Duration.zero);
    expect(order, ['now', 'microtask']);
  });
}
