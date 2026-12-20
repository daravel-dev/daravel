import 'dart:convert';
import 'dart:typed_data';

/// The DER of the rsaEncryption object identifier, 1.2.840.113549.1.1.1.
const List<int> _rsaEncryption = [
  0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, //
];

/// The RSA public key in PEM that [pem] holds, as MySQL writes one
/// (`public_key.pem`, a `BEGIN PUBLIC KEY` block, SubjectPublicKeyInfo) or
/// in PKCS#1 (`BEGIN RSA PUBLIC KEY`): `block` is that block alone, from
/// its `BEGIN` line to its `END` line (the first one when there are
/// several; text around it is left out), or `problem` says what keeps
/// [pem] from being one.
///
/// It reads the structure the MySQL client needs (the modulus and the
/// exponent) with the client's own rules, so that a key it accepts is one
/// the client can encrypt the password with: strict DER (minimal lengths
/// and integers), an odd modulus of 1024 to 16384 bits, an odd exponent of
/// at least 3 below the modulus. It does not judge the key's strength.
({String? block, String? problem}) rsaPublicKey(String pem) {
  final match = RegExp(
    r'-----BEGIN (RSA )?PUBLIC KEY-----([\s\S]*?)-----END \1PUBLIC KEY-----',
  ).firstMatch(pem);
  if (match == null) {
    return (block: null, problem: 'no "BEGIN PUBLIC KEY" block');
  }
  final problem = _problem(match[2]!, pkcs1: match[1] != null);
  return problem == null
      ? (block: match[0]!, problem: null)
      : (block: null, problem: problem);
}

/// What keeps the base64 [body] of a PEM block from being an RSA public
/// key ([pkcs1] for `BEGIN RSA PUBLIC KEY`); null when it is one.
String? _problem(String body, {required bool pkcs1}) {
  final Uint8List der;
  try {
    der = base64.decode(body.replaceAll(RegExp(r'\s'), ''));
  } on FormatException {
    return 'the block is not base64';
  }
  try {
    final top = _Der(der);
    var key = top.sequence();
    top.end();
    if (!pkcs1) {
      final algorithm = key.sequence();
      final oid = algorithm.element(0x06);
      if (!_same(oid, _rsaEncryption)) {
        return 'the key is not an RSA key';
      }
      // The parameters (NULL): the client reads them as DER too.
      algorithm.rest();
      final bits = key.element(0x03);
      key.end();
      if (bits.isEmpty || bits.first != 0) {
        return 'the key is not an RSA key';
      }
      final inner = _Der(Uint8List.sublistView(bits, 1));
      key = inner.sequence();
      inner.end();
    }
    final modulus = _integer(key.element(0x02));
    final exponent = _integer(key.element(0x02));
    key.end();
    if (modulus.isEven || exponent.isEven) {
      return 'the modulus or the exponent is not a positive odd number';
    }
    if (modulus.bitLength < _minModulusBits ||
        modulus.bitLength > _maxModulusBits) {
      return 'the modulus has ${modulus.bitLength} bits, not '
          '$_minModulusBits to $_maxModulusBits';
    }
    if (exponent < BigInt.from(3) || exponent >= modulus) {
      return 'the exponent is not between 3 and the modulus';
    }
  } on FormatException catch (error) {
    return error.message == _notPositive
        ? 'the modulus or the exponent is not a positive odd number'
        : 'the block does not hold an RSA public key';
  }
  return null;
}

/// The MySQL client refuses a longer modulus.
const int _maxModulusBits = 16384;

/// A shorter one leaves too little room for the password in the client's
/// OAEP envelope (42 bytes of padding, then the password and a NUL).
const int _minModulusBits = 1024;

const String _notPositive = 'not a positive integer';

/// The value of a DER INTEGER's [content]: positive (no sign bit) and
/// minimal (a leading zero byte only before a byte with its top bit set).
BigInt _integer(Uint8List content) {
  if (content.isEmpty || content.first & 0x80 != 0) {
    throw const FormatException(_notPositive);
  }
  if (content.length > 1 && content[0] == 0 && content[1] & 0x80 == 0) {
    throw const FormatException('non-minimal integer');
  }
  var value = BigInt.zero;
  for (final byte in content) {
    value = value << 8 | BigInt.from(byte);
  }
  return value;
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
      // DER: the fewest bytes, so no leading zero and no long form for
      // a length below 0x80.
      if (_bytes[_at] == 0) {
        throw const FormatException('non-minimal length');
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = length << 8 | _bytes[_at + i];
      }
      if (length < 0x80) {
        throw const FormatException('non-minimal length');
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

  /// Reads the elements left, whatever their tags.
  void rest() {
    while (_at < _bytes.length) {
      element(_bytes[_at]);
    }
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
