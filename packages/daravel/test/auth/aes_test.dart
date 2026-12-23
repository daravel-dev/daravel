import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Hmac, sha256;
import 'package:cryptography/cryptography.dart' as cg;
import 'package:daravel/daravel.dart';
import 'package:daravel/src/auth/aes.dart';
import 'package:daravel/src/foundation/hmac_sha256.dart';
import 'package:daravel/src/foundation/native_cipher.dart';
import 'package:test/test.dart';

/// Lengths around a block, the padding of a hash and the chunk of the
/// library (8192).
const List<int> _lengths = [
  0, 1, 15, 16, 17, 31, 32, 55, 56, 63, 64, 65, 200, //
  8175, 8176, 8177, 8191, 8192, 8193, 16384, 20000,
];

Future<String> _elsewhere(
  Encrypter encrypter,
  String payload,
  JwtCodec codec,
  String token,
) => Isolate.run(
  () async =>
      '${await encrypter.decryptString(payload)} '
      '${(await codec.verify(token)).subject}',
);

void main() {
  final random = Random(133);
  Uint8List bytes(int length) => Uint8List.fromList([
    for (var i = 0; i < length; i++) random.nextInt(256),
  ]);
  final library = NativeCipher.instance;
  final skip = library == null ? 'libcrypto.so.3 is not here' : null;

  test('the library is there where CI runs on Linux', () {
    if (Platform.isLinux &&
        Platform.environment['CI'] == 'true' &&
        Platform.environment['DARAVEL_NATIVE_CRYPT'] != 'false') {
      expect(library, isNotNull);
    }
  });

  group('AES-256-CBC', () {
    test(
      'of the library and of Dart are the same bytes, and each reads the '
      'other',
      skip: skip,
      () async {
        for (final length in _lengths) {
          final key = bytes(32);
          final iv = bytes(16);
          final clear = bytes(length);
          // The library's own answer, with no way back to Dart in between.
          final padding = 16 - length % 16;
          final blocks = Uint8List.fromList([
            ...clear,
            ...List.filled(padding, padding),
          ]);
          final native = library!.cbc(key, iv, blocks, encrypt: true)!;
          expect(library.cbc(key, iv, native, encrypt: false), blocks);
          expect(aesCbcEncrypt(library, key, iv, clear), native);
          final dart = await aesCbcEncrypt(null, key, iv, clear);
          expect(native, dart, reason: '$length');
          expect(aesCbcDecrypt(library, key, iv, dart), clear);
          expect(await aesCbcDecrypt(null, key, iv, native), clear);
          // What the package makes with its own padding, as before.
          final box = await cg.AesCbc.with256bits(
            macAlgorithm: cg.MacAlgorithm.empty,
          ).encrypt(clear, secretKey: cg.SecretKey(key), nonce: iv);
          expect(dart, box.cipherText, reason: '$length');
        }
      },
    );

    for (final (name, by) in [('library', library), ('Dart', null)]) {
      test('$name: every byte of the padding is read', skip: skip, () async {
        final key = bytes(32);
        final iv = bytes(16);
        Future<Uint8List> ends(List<int> last) async {
          final block = Uint8List(16)..setRange(16 - last.length, 16, last);
          // One block of our own making: the padding goes in the second.
          final two = await aesCbcEncrypt(null, key, iv, block);
          return Uint8List.sublistView(two, 0, 16);
        }

        Future<Uint8List?> open(List<int> last) async =>
            aesCbcDecrypt(by, key, iv, await ends(last));
        expect(await open([4, 4, 4, 4]), Uint8List(12));
        expect(await open([1]), Uint8List(15));
        expect(await open(List.filled(16, 16)), isEmpty);
        for (final wrong in [
          [0],
          [17],
          [255],
          [3, 4, 4, 4],
          [4, 3, 4, 4],
          [4, 4, 3, 4],
          [15, ...List.filled(15, 16)],
        ]) {
          expect(await open(wrong), isNull, reason: '$wrong');
        }
        expect(await aesCbcDecrypt(by, key, iv, Uint8List(0)), isNull);
        expect(await aesCbcDecrypt(by, key, iv, Uint8List(17)), isNull);
      });
    }
  });

  group('AES-256-GCM', () {
    test(
      'of the library and of Dart are the same bytes, and each reads the '
      'other',
      skip: skip,
      () async {
        for (final length in _lengths) {
          final key = bytes(32);
          final iv = bytes(12);
          final clear = bytes(length);
          final native = library!.gcmEncrypt(key, iv, clear)!;
          final dart = await aesGcmEncrypt(null, key, iv, clear);
          expect(native.cipherText, dart.cipherText, reason: '$length');
          expect(native.tag, dart.tag, reason: '$length');
          final opened = Uint8List(length);
          expect(
            library.gcmDecrypt(key, iv, dart.cipherText, dart.tag, opened),
            isTrue,
          );
          expect(opened, clear);
          expect(
            await aesGcmDecrypt(null, key, iv, native.cipherText, native.tag),
            clear,
          );
        }
      },
    );

    test(
      'one bit changed anywhere is refused by both, and no text is given',
      skip: skip,
      () async {
        for (final length in [1, 100, 8193]) {
          final key = bytes(32);
          final iv = bytes(12);
          final box = await aesGcmEncrypt(library, key, iv, bytes(length));
          Uint8List flipped(Uint8List from, int at) =>
              Uint8List.fromList(from)..[at] ^= 1 << random.nextInt(8);
          for (final by in [library, null]) {
            for (final at in [0, length - 1]) {
              expect(
                await aesGcmDecrypt(
                  by,
                  key,
                  iv,
                  flipped(box.cipherText, at),
                  box.tag,
                ),
                isNull,
              );
            }
            for (var at = 0; at < 16; at++) {
              expect(
                await aesGcmDecrypt(
                  by,
                  key,
                  iv,
                  box.cipherText,
                  flipped(box.tag, at),
                ),
                isNull,
              );
            }
            expect(
              await aesGcmDecrypt(
                by,
                key,
                flipped(iv, 3),
                box.cipherText,
                box.tag,
              ),
              isNull,
            );
          }
          final into = Uint8List(length)..fillRange(0, length, 7);
          expect(
            library!.gcmDecrypt(
              key,
              iv,
              box.cipherText,
              flipped(box.tag, 15),
              into,
            ),
            isFalse,
          );
          expect(into, everyElement(0));
        }
      },
    );
  });

  test('HMAC-SHA256 of the library, of Dart and of package:crypto', () {
    for (final keyLength in [0, 1, 32, 63, 64, 65, 200]) {
      final key = bytes(keyLength);
      final native = HmacSha256(key);
      final dart = HmacSha256.inDart(key);
      final reference = Hmac(sha256, key);
      for (final length in _lengths) {
        final message = bytes(length);
        final expected = reference.convert(message);
        for (final mac in [native, dart]) {
          expect(mac.convert(message), expected.bytes);
          expect(mac.hex(message), '$expected');
        }
        if (library != null && keyLength <= 64) {
          Uint8List pad(int by) => Uint8List.fromList([
            for (var i = 0; i < 64; i++) (i < keyLength ? key[i] : 0) ^ by,
          ]);
          final result = Uint8List(32);
          expect(
            library.hmacSha256(pad(0x36), pad(0x5c), message, result),
            isTrue,
          );
          expect(result, expected.bytes);
        }
      }
    }
  });

  group('the library', () {
    test('Linux only, and not with DARAVEL_NATIVE_CRYPT=false', () {
      expect(NativeCipher.wanted(linux: true, environment: const {}), isTrue);
      expect(NativeCipher.wanted(linux: false, environment: const {}), isFalse);
      expect(
        NativeCipher.wanted(
          linux: true,
          environment: const {'DARAVEL_NATIVE_CRYPT': 'false'},
        ),
        isFalse,
      );
    });

    test(
      'is not used when it is missing, is another one or answers wrong',
      skip: skip,
      () {
        expect(NativeCipher.open('libcrypto.so.none'), isNull);
        expect(NativeCipher.open('libc.so.6'), isNull);
        expect(
          NativeCipher.open('libcrypto.so.3', knownAnswers: (_) => false),
          isNull,
        );
        expect(
          NativeCipher.open(
            'libcrypto.so.3',
            knownAnswers: (_) => throw StateError('no answer'),
          ),
          isNull,
        );
        expect(NativeCipher.open('libcrypto.so.3'), isNotNull);
      },
    );

    test(
      'takes no key, vector, tag or block of another length',
      skip: skip,
      () {
        final cipher = library!;
        final key = Uint8List(32);
        for (final wrong in <void Function()>[
          () => cipher.cbc(Uint8List(31), Uint8List(16), key, encrypt: true),
          () => cipher.cbc(key, Uint8List(15), key, encrypt: true),
          () => cipher.cbc(key, Uint8List(16), Uint8List(17), encrypt: true),
          () => cipher.gcmEncrypt(key, Uint8List(16), key),
          () => cipher.gcmDecrypt(
            key,
            Uint8List(12),
            key,
            Uint8List(15),
            Uint8List(32),
          ),
        ]) {
          expect(wrong, throwsArgumentError);
        }
      },
    );
  });

  group('Encrypter', () {
    final key = bytes(32);

    String payload(Map<String, String> parts) =>
        base64.encode(utf8.encode(jsonEncode(parts)));

    test('one that was used, and a key of a token, can be sent to another '
        'isolate', () async {
      final encrypter = Encrypter(key);
      final codec = JwtCodec.hs256('k' * 32);
      final payload = await encrypter.encryptString('text');
      final token = await codec.sign({'sub': '7'});
      expect(await _elsewhere(encrypter, payload, codec, token), 'text 7');
    });

    test('a truncated GCM tag is refused, of whatever length', () async {
      final encrypter = Encrypter(key, cipher: .aes256gcm);
      final parts = (jsonDecode(
        utf8.decode(base64.decode(await encrypter.encryptString('text'))),
      ) as Map<String, Object?>).cast<String, String>();
      final tag = base64.decode(parts['tag']!);
      expect(await encrypter.decryptString(payload(parts)), 'text');
      for (final length in [1, 4, 8, 12, 15]) {
        await expectLater(
          encrypter.decryptString(
            payload({...parts, 'tag': base64.encode(tag.sublist(0, length))}),
          ),
          throwsA(isA<DecryptException>()),
          reason: '$length',
        );
      }
    });

    test('a wrong MAC, a wrong padding and blocks that are not whole give '
        'one and the same answer', () async {
      final encrypter = Encrypter(key);
      final iv = bytes(16);
      final ivText = base64.encode(iv);
      Future<String> answerTo(Uint8List value, {bool macRight = true}) async {
        final valueText = base64.encode(value);
        final mac = Hmac(sha256, key).convert(ascii.encode(ivText + valueText));
        try {
          return await encrypter.decryptString(
            payload({
              'iv': ivText,
              'value': valueText,
              'mac': macRight ? '$mac' : '0' * 64,
              'tag': '',
            }),
          );
        } on Object catch (error) {
          return '${error.runtimeType}: $error';
        }
      }

      final right = await aesCbcEncrypt(null, key, iv, bytes(3)..[0] = 0x41);
      final wrongMac = await answerTo(right, macRight: false);
      expect(wrongMac, startsWith('DecryptException'));
      // Any block of its own: its padding is right once in some 256.
      final noPadding = Uint8List.sublistView(
        await aesCbcEncrypt(null, key, iv, Uint8List(16)),
        0,
        16,
      );
      expect(await answerTo(noPadding), wrongMac);
      expect(await answerTo(Uint8List(0)), wrongMac);
      expect(await answerTo(Uint8List(17)), wrongMac);
    });

    test(
      'reads what an application without the library wrote, and is read '
      'by it',
      skip: skip,
      // It compiles the framework in a process of its own.
      timeout: const Timeout(Duration(minutes: 3)),
      () async {
        final script = File(
          '${Directory.systemTemp.createTempSync('daravel-aes').path}/other.dart',
        );
        addTearDown(() => script.parent.deleteSync(recursive: true));
        script.writeAsStringSync('''
import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/native_cipher.dart';

Future<void> main(List<String> args) async {
  if (NativeCipher.instance != null) throw StateError('not in Dart');
  for (final payload in args.skip(1)) {
    print(await Encrypter.fromAppKey(args.first).decryptString(payload));
  }
  for (final cipher in EncryptionCipher.values) {
    print(await Encrypter.fromAppKey(args.first, cipher: cipher)
        .encryptString('from Dart'));
  }
}
''');
        final appKey = 'base64:${base64.encode(key)}';
        final packages = await Isolate.packageConfig;
        final result = await Process.run(
          Platform.resolvedExecutable,
          [
            '--packages=${packages!.toFilePath()}',
            script.path,
            appKey,
            for (final cipher in EncryptionCipher.values)
              await Encrypter(key, cipher: cipher).encryptString('from C'),
          ],
          environment: const {'DARAVEL_NATIVE_CRYPT': 'false'},
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final lines = const LineSplitter().convert('${result.stdout}');
        expect(lines.take(2), ['from C', 'from C']);
        for (final line in lines.skip(2)) {
          expect(await Encrypter(key).decryptString(line), 'from Dart');
        }
        expect(lines, hasLength(4));
      },
    );
  });
}
