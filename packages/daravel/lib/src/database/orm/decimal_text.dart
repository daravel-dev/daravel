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

  static final RegExp _form = RegExp(
    r'^([+-]?)(\d*)(?:\.(\d*))?(?:[eE]([+-]?\d+))?$',
  );

  /// Reads [text]: digits with an optional sign, point and exponent, as
  /// Laravel's `decimal` cast does. Null when it is no number, and when its
  /// exponent is over 1000, which Laravel refuses too.
  static DecimalText? tryParse(String text) {
    final match = _form.firstMatch(text);
    if (match == null) {
      return null;
    }
    final negative = match[1] == '-';
    final whole = match[2]!;
    final fraction = match[3] ?? '';
    if (whole.isEmpty && fraction.isEmpty) {
      return null;
    }
    final written = match[4];
    if (written == null) {
      return DecimalText._(negative, whole, fraction);
    }
    final exponent = int.tryParse(written);
    if (exponent == null || exponent.abs() > 1000) {
      return null;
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
