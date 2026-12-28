import 'dart:math';
import 'dart:typed_data';

/// A decimal number as its digits, however many there are.
///
/// The work is done digit by digit, so it takes a time in proportion to their
/// number. `BigInt.parse` and `BigInt.toString` take one that grows with its
/// square, and the digits may be those of a request.
final class DecimalText {
  const DecimalText._(this._negative, this._whole, this._fraction);

  final bool _negative;

  /// The digits before the point, with any zeros that lead them.
  final String _whole;

  /// The digits after the point.
  final String _fraction;

  static const int _zero = 0x30;
  static const int _five = 0x35;
  static const int _nine = 0x39;

  static const int _plus = 0x2B;
  static const int _minus = 0x2D;
  static const int _point = 0x2E;

  /// Whether PHP takes [text], without white space around it, for a number:
  /// digits with an optional sign, point and exponent.
  static bool isNumeric(String text) => _parts(text) != null;

  /// Where the digits before the point and after it are, and the exponent, or
  /// more than 1000 for any above that. Null for what is no number.
  ///
  /// Not with a pattern: that ends in a StackOverflowError at some million
  /// digits.
  static ({int start, int end, int from, int to, int exponent})? _parts(
    String text,
  ) {
    int unit(int at) => at < text.length ? text.codeUnitAt(at) : -1;
    int behindSign(int at) => switch (unit(at)) {
      _plus || _minus => at + 1,
      _ => at,
    };
    int behindDigits(int at) {
      while (unit(at) >= _zero && unit(at) <= _nine) {
        at++;
      }
      return at;
    }

    final start = behindSign(0);
    final end = behindDigits(start);
    final from = unit(end) == _point ? end + 1 : end;
    final to = behindDigits(from);
    if (end == start && to == from) {
      return null;
    }
    var exponent = 0;
    if (to < text.length) {
      final first = behindSign(to + 1);
      final last = behindDigits(first);
      // `e` or `E`.
      if (unit(to) | 0x20 != 0x65 || last == first || last < text.length) {
        return null;
      }
      for (var at = first; at < last && exponent <= 1000; at++) {
        exponent = exponent * 10 + unit(at) - _zero;
      }
      if (unit(to + 1) == _minus) {
        exponent = -exponent;
      }
    }
    return (start: start, end: end, from: from, to: to, exponent: exponent);
  }

  /// Reads [text]: digits with an optional sign, point and exponent, as
  /// Laravel's `decimal` cast does. Null when it is no number, and when its
  /// exponent is over 1000, which Laravel refuses too.
  static DecimalText? tryParse(String text) {
    final parts = _parts(text);
    if (parts == null || parts.exponent.abs() > 1000) {
      return null;
    }
    final negative = text.codeUnitAt(0) == _minus;
    final whole = text.substring(parts.start, parts.end);
    final fraction = text.substring(parts.from, parts.to);
    final exponent = parts.exponent;
    if (exponent == 0) {
      return DecimalText._(negative, whole, fraction);
    }
    final digits = '$whole$fraction';
    final point = whole.length + exponent;
    if (point <= 0) {
      return DecimalText._(negative, '', '${'0' * -point}$digits');
    }
    final padded = digits.padRight(point, '0');
    return DecimalText._(
      negative,
      padded.substring(0, point),
      padded.substring(point),
    );
  }

  /// The exact sum.
  DecimalText operator +(DecimalText other) {
    // One more digit before the point, for the carry.
    final whole = max(_whole.length, other._whole.length) + 1;
    final places = max(_fraction.length, other._fraction.length);
    final mine = _aligned(whole, places);
    final others = other._aligned(whole, places);
    // Of texts of one length the larger number is the later one.
    final (large, small, negative) = mine.compareTo(others) >= 0
        ? (mine, others, _negative)
        : (others, mine, other._negative);
    final step = _negative == other._negative ? 1 : -1;
    final sum = Uint8List(large.length);
    var carry = 0;
    for (var i = sum.length - 1; i >= 0; i--) {
      final digit =
          large.codeUnitAt(i) + step * (small.codeUnitAt(i) - _zero) + carry;
      carry = digit > _nine
          ? 1
          : digit < _zero
          ? -1
          : 0;
      sum[i] = digit - 10 * carry;
    }
    return DecimalText._(
      negative,
      String.fromCharCodes(sum, 0, whole),
      String.fromCharCodes(sum, whole),
    );
  }

  String _aligned(int whole, int places) =>
      '${_whole.padLeft(whole, '0')}${_fraction.padRight(places, '0')}';

  /// The number with exactly [places] digits after the point, rounded half up.
  String toFixed(int places) {
    final cut = _fraction.length > places;
    final kept = cut
        ? _fraction.substring(0, places)
        : _fraction.padRight(places, '0');
    // The zero in front takes the carry of 9.99.
    final digits = Uint8List.fromList('0$_whole$kept'.codeUnits);
    if (cut && _fraction.codeUnitAt(places) >= _five) {
      var at = digits.length - 1;
      while (digits[at] == _nine) {
        digits[at--] = _zero;
      }
      digits[at]++;
    }
    final point = digits.length - places;
    var start = 0;
    while (start < point - 1 && digits[start] == _zero) {
      start++;
    }
    final sign = _negative && digits.any((digit) => digit != _zero) ? '-' : '';
    final whole = String.fromCharCodes(digits, start, point);
    return places == 0
        ? '$sign$whole'
        : '$sign$whole.${String.fromCharCodes(digits, point)}';
  }
}
