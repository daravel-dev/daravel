import 'p256_encoding.dart';

/// A point of P-256 as `x / z²`, `y / z³` (Jacobian coordinates, in which
/// adding needs no division); `z` is 0 for the point at infinity.
///
/// For the systems without `libcrypto` (`NativeEcdsaP256`). As fast as
/// [BigInt] is, and like it not in constant time.
final class P256Point {
  P256Point._(this._x, this._y, this._z);

  /// The point of [bytes], which `p256IsPublicKey` accepts.
  factory P256Point.of(List<int> bytes) => P256Point._(
    p256Integer(bytes.sublist(1, 33)),
    p256Integer(bytes.sublist(33, 65)),
    BigInt.one,
  );

  /// The generator G.
  static final P256Point generator = P256Point._(
    BigInt.parse(
      '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
      radix: 16,
    ),
    BigInt.parse(
      '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
      radix: 16,
    ),
    BigInt.one,
  );

  static final P256Point _infinity = P256Point._(
    BigInt.one,
    BigInt.one,
    BigInt.zero,
  );

  final BigInt _x;
  final BigInt _y;
  final BigInt _z;

  bool get isInfinity => _z == BigInt.zero;

  /// The coordinates; not of the point at infinity, which has none.
  (BigInt x, BigInt y) get affine {
    final inverse = _z.modInverse(p256Prime);
    final square = inverse * inverse % p256Prime;
    return (_x * square % p256Prime, _y * square * inverse % p256Prime);
  }

  /// `2 * this`, with the curve's a = -3.
  P256Point get doubled {
    if (isInfinity) {
      return this;
    }
    final delta = _z * _z % p256Prime;
    final gamma = _y * _y % p256Prime;
    final beta = _x * gamma % p256Prime;
    final alpha = _three * (_x - delta) * (_x + delta) % p256Prime;
    final x = (alpha * alpha - (beta << 3)) % p256Prime;
    return P256Point._(
      x,
      (alpha * ((beta << 2) - x) - ((gamma * gamma) << 3)) % p256Prime,
      ((_y * _z) << 1) % p256Prime,
    );
  }

  P256Point operator +(P256Point other) {
    if (isInfinity) {
      return other;
    }
    if (other.isInfinity) {
      return this;
    }
    final z1 = _z * _z % p256Prime;
    final z2 = other._z * other._z % p256Prime;
    final u = _x * z2 % p256Prime;
    final s = _y * other._z * z2 % p256Prime;
    final h = (other._x * z1 - u) % p256Prime;
    final r = (other._y * _z * z1 - s) % p256Prime;
    if (h == BigInt.zero) {
      // The same x: the same point, or its opposite.
      return r == BigInt.zero ? doubled : _infinity;
    }
    final h2 = h * h % p256Prime;
    final h3 = h2 * h % p256Prime;
    final v = u * h2 % p256Prime;
    final x = (r * r - h3 - (v << 1)) % p256Prime;
    return P256Point._(
      x,
      (r * (v - x) - s * h3) % p256Prime,
      h * _z * other._z % p256Prime,
    );
  }

  /// `scalar * this`, for a scalar from 1 to n - 1, by Montgomery's ladder:
  /// it may be a secret, so the steps are the same for each. One with less
  /// bits would take fewer, and enough nonces that are known to be short give
  /// the key away; so n, which changes nothing, is added until it has 257.
  P256Point operator *(BigInt scalar) {
    var fixed = scalar + p256Order;
    if (fixed.bitLength < 257) {
      fixed += p256Order;
    }
    var low = this;
    var high = doubled;
    for (var i = 255; i >= 0; i--) {
      if (_bit(fixed, i)) {
        low = low + high;
        high = high.doubled;
      } else {
        high = low + high;
        low = low.doubled;
      }
    }
    return low;
  }

  /// `a * p + b * q`, for scalars that are no secret.
  static P256Point sum(BigInt a, P256Point p, BigInt b, P256Point q) {
    final both = p + q;
    var result = _infinity;
    for (var i = 255; i >= 0; i--) {
      result = result.doubled;
      final step = switch ((_bit(a, i), _bit(b, i))) {
        (true, true) => both,
        (true, false) => p,
        (false, true) => q,
        (false, false) => null,
      };
      if (step != null) {
        result = result + step;
      }
    }
    return result;
  }

  static final BigInt _three = BigInt.from(3);

  static bool _bit(BigInt value, int index) => (value >> index).isOdd;
}
