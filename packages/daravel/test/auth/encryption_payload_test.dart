import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:cryptography/cryptography.dart' as cg;
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Laravel's `Encrypter::decrypt`, step by step, without the framework's
/// shortcuts.
Future<String> _open(String payload, List<int> key) async {
  final fields =
      jsonDecode(utf8.decode(base64.decode(payload))) as Map<String, Object?>;
  expect(fields.keys, ['iv', 'value', 'mac', 'tag']);
  expect(fields['tag'], '');
  expect(
    fields['mac'],
    '${Hmac(sha256, key).convert(utf8.encode('${fields['iv']}${fields['value']}'))}',
  );
  final clear = await cg.AesCbc.with256bits(macAlgorithm: cg.MacAlgorithm.empty)
      .decrypt(
        cg.SecretBox(
          base64.decode(fields['value']! as String),
          nonce: base64.decode(fields['iv']! as String),
          mac: cg.Mac.empty,
        ),
        secretKey: cg.SecretKey(key),
      );
  return utf8.decode(clear);
}

String _payload(Map<String, Object?> fields) =>
    base64.encode(utf8.encode(jsonEncode(fields)));

void main() {
  final random = Random(256);
  List<int> newKey() => [for (var i = 0; i < 32; i++) random.nextInt(256)];

  test('a payload is the JSON text of its four fields', () async {
    final key = newKey();
    final encrypter = Encrypter(key);
    for (var length = 0; length < 70; length++) {
      final text = [
        for (var i = 0; i < length; i++) random.nextInt(5) == 0 ? 'é' : 'a',
      ].join();
      final payload = await encrypter.encryptString(text);
      expect(await _open(payload, key), text);
      expect(
        payload,
        _payload(
          jsonDecode(utf8.decode(base64.decode(payload)))
              as Map<String, Object?>,
        ),
      );
      expect(await encrypter.decryptString(payload), text);
    }
  });

  test('other spellings of a payload are read too', () async {
    final encrypter = Encrypter(newKey());
    // Long enough for its base64 to have a slash in it.
    final payload = await encrypter.encryptString('text ' * 200);
    final json = utf8.decode(base64.decode(payload));
    final fields = jsonDecode(json) as Map<String, Object?>;
    expect('${fields['value']}', contains('/'));
    for (final spelling in [
      // PHP's json_encode() escapes the slash.
      json.replaceAll('/', r'\/'),
      json.replaceAll(',', ', '),
      jsonEncode({...fields}..remove('tag')),
      jsonEncode({...fields, 'tag': null}),
      jsonEncode({
        for (final name in ['tag', 'mac', 'value', 'iv']) name: fields[name],
      }),
    ]) {
      expect(
        await encrypter.decryptString(base64.encode(utf8.encode(spelling))),
        'text ' * 200,
        reason: spelling.substring(0, 60),
      );
    }
  });

  test('no single changed character of a payload is accepted', () async {
    final encrypter = Encrypter(newKey());
    final payload = await encrypter.encryptString('secret');
    final json = utf8.decode(base64.decode(payload));
    for (var i = 0; i < json.length; i++) {
      for (final other in ['A', '"', r'\', '\u0000', 'é', '']) {
        if (json[i] == other) {
          continue;
        }
        final changed = json.replaceRange(i, i + 1, other);
        if (i > json.indexOf('"tag') && changed.endsWith('":""}')) {
          // Another name for the tag: it has none, as before Laravel 9.
          continue;
        }
        await expectLater(
          encrypter.decryptString(base64.encode(utf8.encode(changed))),
          throwsA(isA<DecryptException>()),
          reason: changed,
        );
      }
    }
  });

  test('a previous key opens, and a key is what its bytes are', () async {
    final old = newKey();
    final now = newKey();
    final payload = await Encrypter(old).encryptString('kept');
    final rotated = Encrypter(now, previousKeys: [old]);
    expect(await rotated.decryptString(payload), 'kept');
    expect(await rotated.decryptString(payload), 'kept');
    expect(
      Encrypter(now).decryptString(payload),
      throwsA(isA<DecryptException>()),
    );
    // As before: the list given is the key.
    final key = newKey();
    final encrypter = Encrypter(key);
    await encrypter.encryptString('first');
    key[0] ^= 1;
    expect(await _open(await encrypter.encryptString('later'), key), 'later');
  });
}
