import 'dart:convert';
import 'dart:typed_data';

/// The DER of the rsaEncryption object identifier, 1.2.840.113549.1.1.1.
const List<int> _rsaEncryption = [
  0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, //
];

/// What keeps [pem] from being an RSA public key in PEM, as MySQL writes
/// one (`public_key.pem`, a `BEGIN PUBLIC KEY` block, SubjectPublicKeyInfo)
/// or in PKCS#1 (`BEGIN RSA PUBLIC KEY`); null when it is one.
///
/// It reads the structure the MySQL client needs (the modulus and the
/// exponent); it does not judge the key's strength.
String? rsaPublicKeyProblem(String pem) {
  final block = RegExp(
    r'-----BEGIN (RSA )?PUBLIC KEY-----([\s\S]*?)-----END \1PUBLIC KEY-----',
  ).firstMatch(pem);
  if (block == null) {
    return 'no "BEGIN PUBLIC KEY" block';
  }
  final Uint8List der;
  try {
    der = base64.decode(block[2]!.replaceAll(RegExp(r'\s'), ''));
  } on FormatException {
    return 'the block is not base64';
  }
  try {
    final top = _Der(der);
    var key = top.sequence();
    top.end();
    if (block[1] == null) {
      final algorithm = key.sequence();
      final oid = algorithm.element(0x06);
      if (!_same(oid, _rsaEncryption)) {
        return 'the key is not an RSA key';
      }
      final bits = key.element(0x03);
      key.end();
      if (bits.isEmpty || bits.first != 0) {
        return 'the key is not an RSA key';
      }
      final inner = _Der(Uint8List.sublistView(bits, 1));
      key = inner.sequence();
      inner.end();
    }
    final modulus = key.element(0x02);
    final exponent = key.element(0x02);
    key.end();
    if (!_positiveOdd(modulus) || !_positiveOdd(exponent)) {
      return 'the modulus or the exponent is not a positive odd number';
    }
  } on FormatException {
    return 'the block does not hold an RSA public key';
  }
  return null;
}

bool _same(Uint8List bytes, List<int> expected) {
  if (bytes.length != expected.length) {
    return false;
  }
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] != expected[i]) {
      return false;
    }
  }
  return true;
}

/// A DER INTEGER's content that is positive (no sign bit) and odd.
bool _positiveOdd(Uint8List integer) =>
    integer.isNotEmpty && integer.first & 0x80 == 0 && integer.last.isOdd;

/// Reads DER elements one after the other; a [FormatException] for any
/// that is cut short or malformed.
final class _Der {
  _Der(this._bytes);

  final Uint8List _bytes;
  int _at = 0;

  /// The content of the next element, which must have [tag].
  Uint8List element(int tag) {
    if (_at + 2 > _bytes.length || _bytes[_at] != tag) {
      throw const FormatException('unexpected element');
    }
    var length = _bytes[_at + 1];
    _at += 2;
    if (length & 0x80 != 0) {
      final count = length & 0x7f;
      if (count == 0 || count > 4 || _at + count > _bytes.length) {
        throw const FormatException('bad length');
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = length << 8 | _bytes[_at + i];
      }
      _at += count;
    }
    if (_at + length > _bytes.length) {
      throw const FormatException('cut short');
    }
    final content = Uint8List.sublistView(_bytes, _at, _at + length);
    _at += length;
    return content;
  }

  /// A reader of the next element, a SEQUENCE.
  _Der sequence() => _Der(element(0x30));

  /// Throws unless every byte was read.
  void end() {
    if (_at != _bytes.length) {
      throw const FormatException('trailing bytes');
    }
  }
}
