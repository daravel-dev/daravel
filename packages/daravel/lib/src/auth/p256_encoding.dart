import 'dart:convert';
import 'dart:typed_data';

/// The order `n` of the NIST P-256 group (`secp256r1`, `prime256v1`).
final BigInt p256Order = BigInt.parse(
  'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
  radix: 16,
);

/// The prime `p` of P-256's field.
final BigInt p256Prime = BigInt.parse(
  'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
  radix: 16,
);

/// The `b` of P-256's curve `y² = x³ - 3x + b`.
final BigInt _b = BigInt.parse(
  '5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b',
  radix: 16,
);

/// `id-ecPublicKey` (1.2.840.10045.2.1), DER.
const List<int> _ecPublicKeyOid = [
  0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, //
];

/// `prime256v1` (1.2.840.10045.3.1.7), DER.
const List<int> _p256Oid = [
  0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, //
];

/// What comes before the 65 bytes of the point in the SubjectPublicKeyInfo
/// of a P-256 key: SEQUENCE { SEQUENCE { id-ecPublicKey, prime256v1 },
/// BIT STRING (no unused bits) }.
const List<int> _spkiPrefix = [
  0x30, 0x59, 0x30, 0x13, ..._ecPublicKeyOid, ..._p256Oid, //
  0x03, 0x42, 0x00,
];

/// [value] as an unsigned big-endian integer.
BigInt p256Integer(List<int> value) {
  var result = BigInt.zero;
  for (final byte in value) {
    result = (result << 8) | BigInt.from(byte & 0xff);
  }
  return result;
}

/// [value] in [length] big-endian bytes; [value] must fit.
Uint8List p256Bytes(BigInt value, [int length = 32]) {
  final bytes = Uint8List(length);
  var rest = value;
  for (var i = length - 1; i >= 0; i--) {
    bytes[i] = (rest & BigInt.from(0xff)).toInt();
    rest >>= 8;
  }
  return bytes;
}

/// Whether [point] is an uncompressed P-256 point (`04 || x || y`, 65
/// bytes) on the curve, with both coordinates below the field's prime: the
/// public keys the signatures are checked with. The point at infinity has
/// no such encoding.
bool p256IsPublicKey(List<int> point) {
  if (point.length != 65 || point[0] != 0x04) {
    return false;
  }
  for (final byte in point) {
    if (byte < 0 || byte > 255) {
      return false;
    }
  }
  final x = p256Integer(point.sublist(1, 33));
  final y = p256Integer(point.sublist(33));
  if (x >= p256Prime || y >= p256Prime) {
    return false;
  }
  return (y * y - _rightSide(x)) % p256Prime == BigInt.zero;
}

/// `x³ - 3x + b`, mod p.
BigInt _rightSide(BigInt x) =>
    (x.modPow(BigInt.from(3), p256Prime) - BigInt.from(3) * x + _b) % p256Prime;

/// Whether [scalar] is a P-256 private key: 32 bytes for a number from 1
/// to n - 1.
bool p256IsPrivateKey(List<int> scalar) {
  if (scalar.length != 32) {
    return false;
  }
  for (final byte in scalar) {
    if (byte < 0 || byte > 255) {
      return false;
    }
  }
  final d = p256Integer(scalar);
  return d > BigInt.zero && d < p256Order;
}

/// The uncompressed point of a compressed one (`02`/`03 || x`, 33 bytes);
/// null when x has no point on the curve. P-256's p is 3 mod 4, so the
/// square root is a power.
Uint8List? _decompress(List<int> point) {
  final x = p256Integer(point.sublist(1));
  if (x >= p256Prime) {
    return null;
  }
  final right = _rightSide(x);
  var y = right.modPow((p256Prime + BigInt.one) >> 2, p256Prime);
  if ((y * y) % p256Prime != right) {
    return null;
  }
  if (y.isOdd != (point[0] == 0x03)) {
    y = (p256Prime - y) % p256Prime;
  }
  return Uint8List.fromList([0x04, ...p256Bytes(x), ...p256Bytes(y)]);
}

/// The SubjectPublicKeyInfo (DER) of the P-256 [point], as `openssl ec
/// -pubout` writes it and `d2i_PUBKEY` reads it.
Uint8List p256Spki(List<int> point) =>
    Uint8List.fromList([..._spkiPrefix, ...point]);

/// The SEC 1 `ECPrivateKey` (DER) of [scalar], with the curve and without
/// the public key: `SEQUENCE { 1, OCTET STRING d, [0] prime256v1 }`.
Uint8List p256Sec1(List<int> scalar) => Uint8List.fromList([
  0x30, 0x31, 0x02, 0x01, 0x01, 0x04, 0x20, ...scalar, //
  0xa0, 0x0a, ..._p256Oid,
]);

/// The DER `SEQUENCE { INTEGER r, INTEGER s }` of the 64-byte JWS
/// signature [raw] (`r || s`, RFC 7518, section 3.4), each integer in its
/// shortest form: what OpenSSL verifies.
Uint8List p256DerSignature(List<int> raw) {
  List<int> integer(List<int> half) {
    var start = 0;
    while (start < half.length - 1 && half[start] == 0) {
      start++;
    }
    final body = [if (half[start] >= 0x80) 0, ...half.sublist(start)];
    return [0x02, body.length, ...body];
  }

  final content = [...integer(raw.sublist(0, 32)), ...integer(raw.sublist(32))];
  return Uint8List.fromList([0x30, content.length, ...content]);
}

/// The 64-byte JWS signature (`r || s`) of the DER signature [der], as
/// OpenSSL writes it; null when [der] is not a DER `SEQUENCE` of two
/// positive integers of at most 32 bytes, with nothing after it.
Uint8List? p256RawSignature(List<int> der) {
  final reader = _Der(der);
  final sequence = reader.read(0x30);
  if (sequence == null || !reader.atEnd) {
    return null;
  }
  final inner = _Der(sequence);
  final raw = Uint8List(64);
  for (final offset in [0, 32]) {
    final value = inner.read(0x02);
    if (value == null || value.isEmpty || value[0] >= 0x80) {
      return null;
    }
    var start = 0;
    while (start < value.length - 1 && value[start] == 0) {
      start++;
    }
    final digits = value.length - start;
    if (digits > 32) {
      return null;
    }
    raw.setRange(offset + 32 - digits, offset + 32, value, start);
  }
  return inner.atEnd ? raw : null;
}

/// The DER of the PEM block in [pem] whose label is one of [labels], and
/// that label. A [FormatException] when there is none, or its base64 is
/// not.
({String label, Uint8List der}) p256Pem(String pem, Set<String> labels) {
  final text = pem.replaceAll(r'\n', '\n');
  final begin = RegExp(r'-----BEGIN ([A-Z0-9 ]+)-----').firstMatch(text);
  if (begin == null) {
    throw const FormatException('No PEM block.');
  }
  final label = begin.group(1)!;
  if (!labels.contains(label)) {
    throw FormatException(
      'A PEM block of $label, where ${labels.join(' or ')} is wanted'
      '${label.contains('ENCRYPTED') ? ' (an encrypted key is not read)' : ''}.',
    );
  }
  final end = text.indexOf('-----END $label-----', begin.end);
  if (end == -1) {
    throw FormatException('The PEM block of $label has no END line.');
  }
  final block = text.substring(begin.end, end);
  if (block.contains('ENCRYPTED')) {
    throw FormatException(
      'The PEM block of $label is encrypted; an encrypted key is not read.',
    );
  }
  final body = block.replaceAll(RegExp(r'\s'), '');
  try {
    return (label: label, der: base64.decode(body));
  } on FormatException {
    throw FormatException('The PEM block of $label is not base64.');
  }
}

/// The uncompressed point of the P-256 SubjectPublicKeyInfo [der]; a
/// compressed point is accepted and decompressed. A [FormatException] for
/// anything else: another curve or key type, a point not on the curve,
/// or bytes left over.
Uint8List p256PublicKeyFromSpki(List<int> der) {
  final reader = _Der(der);
  final spki = reader.read(0x30);
  if (spki == null || !reader.atEnd) {
    throw const FormatException('Not a SubjectPublicKeyInfo.');
  }
  final inner = _Der(spki);
  final algorithm = inner.readWhole(0x30);
  final bits = inner.read(0x03);
  if (algorithm == null || bits == null || !inner.atEnd) {
    throw const FormatException('Not a SubjectPublicKeyInfo.');
  }
  if (!_sameBytes(algorithm, [0x30, 0x13, ..._ecPublicKeyOid, ..._p256Oid])) {
    throw const FormatException('Not a P-256 (prime256v1) EC public key.');
  }
  if (bits.isEmpty || bits[0] != 0) {
    throw const FormatException('Not a P-256 point.');
  }
  return _point(bits.sublist(1));
}

/// The point of [encoded] (SEC 1, uncompressed or compressed), checked to
/// be on the curve.
Uint8List _point(List<int> encoded) {
  final Uint8List? point;
  if (encoded.length == 33 && (encoded[0] == 0x02 || encoded[0] == 0x03)) {
    point = _decompress(encoded);
  } else {
    point = Uint8List.fromList(encoded);
  }
  if (point == null || !p256IsPublicKey(point)) {
    throw const FormatException('Not a point of P-256.');
  }
  return point;
}

/// The private scalar (32 bytes) of a SEC 1 `ECPrivateKey` or a PKCS#8
/// `PrivateKeyInfo` holding one ([der]), and the public point when the key
/// carries it. A [FormatException] for another curve or key type, a
/// scalar out of range, or a malformed key.
({Uint8List privateKey, Uint8List? publicKey}) p256PrivateKeyFromDer(
  List<int> der,
) {
  final reader = _Der(der);
  final key = reader.read(0x30);
  if (key == null || !reader.atEnd) {
    throw const FormatException('Not an EC private key.');
  }
  final inner = _Der(key);
  final version = inner.read(0x02);
  if (version != null && version.length == 1 && version[0] == 0) {
    // PKCS#8: version 0, the algorithm, the SEC 1 key in an OCTET STRING.
    final algorithm = inner.readWhole(0x30);
    final sec1 = inner.read(0x04);
    if (algorithm == null || sec1 == null) {
      throw const FormatException('Not a PKCS#8 private key.');
    }
    if (!_sameBytes(algorithm, [0x30, 0x13, ..._ecPublicKeyOid, ..._p256Oid])) {
      throw const FormatException('Not a P-256 (prime256v1) EC private key.');
    }
    // RFC 5208, section 5: `attributes [0] IMPLICIT` may follow, once, and
    // nothing else (a public key [1] is version 1's, RFC 5958).
    if (inner.peek == 0xa0 && !_attributes(inner.read(0xa0))) {
      throw const FormatException('Not a PKCS#8 private key.');
    }
    if (!inner.atEnd) {
      throw const FormatException('Not a PKCS#8 private key.');
    }
    return _sec1(sec1, curveKnown: true);
  }
  return _sec1(der, curveKnown: false);
}

/// Whether [content] is a whole `SET OF Attribute` (RFC 5208, section 5;
/// RFC 2985): each a `SEQUENCE { OID, SET OF ANY }`, every value a whole
/// TLV, nothing more.
bool _attributes(Uint8List? content) {
  if (content == null) {
    return false;
  }
  final set = _Der(content);
  while (!set.atEnd) {
    final attribute = set.read(0x30);
    if (attribute == null) {
      return false;
    }
    final fields = _Der(attribute);
    final oid = fields.read(0x06);
    final values = fields.read(0x31);
    if (oid == null || oid.isEmpty || values == null || !fields.atEnd) {
      return false;
    }
    final any = _Der(values);
    while (!any.atEnd) {
      final tag = any.peek;
      // A tag number past 30 takes more bytes, which no attribute of a
      // key needs.
      if (tag & 0x1f == 0x1f || any.read(tag) == null) {
        return false;
      }
    }
  }
  return true;
}

({Uint8List privateKey, Uint8List? publicKey}) _sec1(
  List<int> der, {
  required bool curveKnown,
}) {
  final reader = _Der(der);
  final key = reader.read(0x30);
  if (key == null || !reader.atEnd) {
    throw const FormatException('Not a SEC 1 EC private key.');
  }
  final inner = _Der(key);
  final version = inner.read(0x02);
  final scalar = inner.read(0x04);
  if (version == null ||
      version.length != 1 ||
      version[0] != 1 ||
      scalar == null) {
    throw const FormatException('Not a SEC 1 EC private key.');
  }
  // RFC 5915, section 3: `parameters [0]`, then `publicKey [1]`, each
  // optional and at most once, and nothing after them.
  var namedCurve = false;
  Uint8List? public;
  if (inner.peek == 0xa0) {
    final value = inner.read(0xa0);
    if (value == null) {
      throw const FormatException('Not a SEC 1 EC private key.');
    }
    if (!_sameBytes(value, _p256Oid)) {
      throw const FormatException('Not a P-256 (prime256v1) EC private key.');
    }
    namedCurve = true;
  }
  if (inner.peek == 0xa1) {
    final value = inner.read(0xa1);
    final field = value == null ? null : _Der(value);
    final bits = field?.read(0x03);
    if (field == null ||
        bits == null ||
        !field.atEnd ||
        bits.isEmpty ||
        bits[0] != 0) {
      throw const FormatException('Not a SEC 1 EC private key.');
    }
    public = _point(bits.sublist(1));
  }
  if (!inner.atEnd) {
    throw const FormatException('Not a SEC 1 EC private key.');
  }
  if (!curveKnown && !namedCurve) {
    throw const FormatException(
      'A SEC 1 EC private key without its curve: P-256 cannot be told.',
    );
  }
  // A scalar of fewer than 32 bytes is padded, as OpenSSL reads it.
  if (scalar.length > 32) {
    throw const FormatException('Not a P-256 private key.');
  }
  final padded = Uint8List(32)..setRange(32 - scalar.length, 32, scalar);
  if (!p256IsPrivateKey(padded)) {
    throw const FormatException('Not a P-256 private key.');
  }
  return (privateKey: padded, publicKey: public);
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

/// A reader of DER: definite lengths, short or long form, in the bounds
/// of what it reads.
final class _Der {
  _Der(this._bytes);

  final List<int> _bytes;
  int _offset = 0;

  bool get atEnd => _offset == _bytes.length;

  int get peek => atEnd ? -1 : _bytes[_offset];

  /// The value of the next element if its tag is [tag]; null otherwise
  /// or when it does not fit.
  Uint8List? read(int tag) => _next(tag)?.value;

  /// The next element whole (tag, length and value) if its tag is [tag].
  Uint8List? readWhole(int tag) {
    final start = _offset;
    final element = _next(tag);
    return element == null
        ? null
        : Uint8List.fromList(_bytes.sublist(start, element.end));
  }

  ({Uint8List value, int end})? _next(int tag) {
    if (_offset + 2 > _bytes.length || _bytes[_offset] != tag) {
      return null;
    }
    var position = _offset + 1;
    var length = _bytes[position++];
    if (length == 0x80 || length == 0xff) {
      return null;
    }
    if (length > 0x80) {
      final count = length - 0x80;
      if (count > 2 || position + count > _bytes.length) {
        return null;
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | _bytes[position++];
      }
      // The long form only where the short one cannot say it.
      if (length < 0x80) {
        return null;
      }
    }
    final end = position + length;
    if (end > _bytes.length) {
      return null;
    }
    _offset = end;
    return (value: Uint8List.fromList(_bytes.sublist(position, end)), end: end);
  }
}
