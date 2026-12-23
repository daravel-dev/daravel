import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as cg;

import '../foundation/native_cipher.dart';

/// What AES-256-GCM makes of a text: as many bytes, and a tag of 16.
typedef AesGcmBox = ({Uint8List cipherText, Uint8List tag});

/// [clear] by AES-256-CBC with the padding of PKCS #7, under the 32 bytes of
/// [key] from the 16 of [iv]: at once by [library], later by
/// `package:cryptography` where that is null or fails. The bytes are the
/// same.
FutureOr<Uint8List> aesCbcEncrypt(
  NativeCipher? library,
  List<int> key,
  Uint8List iv,
  Uint8List clear,
) {
  // As many bytes as are missing to whole blocks, one at least, each saying
  // how many.
  final padding = 16 - clear.length % 16;
  final length = clear.length + padding;
  final blocks = Uint8List(length)
    ..setRange(0, clear.length, clear)
    ..fillRange(clear.length, length, padding);
  return library?.cbc(key, iv, blocks, encrypt: true) ??
      _cbcCipher
          .encrypt(blocks, secretKey: cg.SecretKey(key), nonce: iv)
          .then((box) => _bytesOf(box.cipherText));
}

/// The text of which [aesCbcEncrypt] made [cipherText]. Null when that is
/// not whole blocks, or they do not end with a padding.
///
/// Null tells whoever changed the last block that its padding is wrong:
/// only for a [cipherText] whose MAC was found right first.
FutureOr<Uint8List?> aesCbcDecrypt(
  NativeCipher? library,
  List<int> key,
  Uint8List iv,
  Uint8List cipherText,
) {
  if (cipherText.isEmpty || cipherText.length % 16 != 0) {
    return null;
  }
  final blocks = library?.cbc(key, iv, cipherText, encrypt: false);
  return blocks != null
      ? _withoutPadding(blocks)
      : _cbcCipher
            .decrypt(
              cg.SecretBox(cipherText, nonce: iv, mac: cg.Mac.empty),
              secretKey: cg.SecretKey(key),
            )
            .then((blocks) => _withoutPadding(_bytesOf(blocks)));
}

/// CBC over whole blocks: the padding is made and checked here, so that it
/// is the same check whoever decrypts. That of `package:cryptography` leaves
/// out the first byte of the padding, where OpenSSL, and so PHP, reads all.
final cg.AesCbc _cbcCipher = cg.AesCbc.with256bits(
  macAlgorithm: cg.MacAlgorithm.empty,
  paddingAlgorithm: cg.PaddingAlgorithm.zero,
);

Uint8List? _withoutPadding(Uint8List blocks) {
  final padding = blocks.last;
  if (padding == 0 || padding > 16) {
    return null;
  }
  final length = blocks.length - padding;
  var wrong = 0;
  for (var i = length; i < blocks.length; i++) {
    wrong |= blocks[i] ^ padding;
  }
  return wrong == 0 ? Uint8List.sublistView(blocks, 0, length) : null;
}

/// [clear] by AES-256-GCM, under the 32 bytes of [key] and the 12 of [iv]:
/// by [library] or `package:cryptography`, as [aesCbcEncrypt].
FutureOr<AesGcmBox> aesGcmEncrypt(
  NativeCipher? library,
  List<int> key,
  Uint8List iv,
  Uint8List clear,
) =>
    library?.gcmEncrypt(key, iv, clear) ??
    cg.AesGcm.with256bits()
        .encrypt(clear, secretKey: cg.SecretKey(key), nonce: iv)
        .then(
          (box) => (
            cipherText: _bytesOf(box.cipherText),
            tag: _bytesOf(box.mac.bytes),
          ),
        );

/// The text of which [aesGcmEncrypt] made [cipherText] and the 16 bytes of
/// [tag]; null when it did not.
FutureOr<Uint8List?> aesGcmDecrypt(
  NativeCipher? library,
  List<int> key,
  Uint8List iv,
  Uint8List cipherText,
  Uint8List tag,
) {
  final clear = Uint8List(cipherText.length);
  return switch (library?.gcmDecrypt(key, iv, cipherText, tag, clear)) {
    true => clear,
    false => null,
    null => _gcmDecryptInDart(key, iv, cipherText, tag),
  };
}

Future<Uint8List?> _gcmDecryptInDart(
  List<int> key,
  Uint8List iv,
  Uint8List cipherText,
  Uint8List tag,
) async {
  try {
    return _bytesOf(
      await cg.AesGcm.with256bits().decrypt(
        cg.SecretBox(cipherText, nonce: iv, mac: cg.Mac(tag)),
        secretKey: cg.SecretKey(key),
      ),
    );
  } on cg.SecretBoxAuthenticationError {
    return null;
  }
}

Uint8List _bytesOf(List<int> bytes) =>
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
