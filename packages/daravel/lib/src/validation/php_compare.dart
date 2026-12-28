/// PHP 8's comparisons of input values, as Laravel's `distinct` and
/// `in_array` make them, and an index that answers "how many of these
/// values equal this one" without comparing it with each.
///
/// Input values are what JSON or a form gives: null, a bool, an int, a
/// double, a String, or a list or map (a PHP array).
library;

import 'dart:collection';
import 'dart:typed_data';

import '../foundation/secret_hash.dart';
import 'case_folding.dart';

/// The number of a PHP 8 numeric string (`'5'`, `' 1.5 '`, `'1e3'`,
/// `'.5'`), `null` for any other (`'0x1A'`, `'1,5'`, `'abc'`). An integer
/// beyond 64 bits is a float, as in PHP (`'99999999999999999999'` is
/// `1e20`).
///
/// Read by hand in one pass, without a regular expression: Dart's engine
/// keeps a backtracking entry for each repeat of `\d+`, so the pattern
/// used before (`^[ \t\n\r\v\f]*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?
/// \d+)?)[ \t\n\r\v\f]*$`) took 250 ms on a million digits and threw a
/// `StackOverflowError` from about 4 200 000 (`distinct` and `in_array`
/// read every value through here).
num? phpNumeric(String value) {
  final text = _phpNumericText(value);
  if (text == null) {
    return null;
  }
  var floating = false;
  for (var i = 0; i < text.length && !floating; i++) {
    final c = text.codeUnitAt(i);
    floating = c == 0x2E || c == 0x45 || c == 0x65; // . E e
  }
  return floating
      ? double.parse(text.endsWith('.') ? '${text}0' : text)
      : int.tryParse(text) ?? double.parse(text);
}

/// The number in [value] without the white space PHP allows around it
/// (space, `\t`, `\n`, `\r`, `\v`, `\f`), when the rest is
/// `[+-]?(digits[.digits?] | .digits)([eE][+-]?digits)?`; `null` otherwise.
String? _phpNumericText(String value) {
  bool space(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0D);
  bool digit(int c) => c >= 0x30 && c <= 0x39;
  final length = value.length;
  var i = 0;
  while (i < length && space(value.codeUnitAt(i))) {
    i++;
  }
  final start = i;
  if (i < length &&
      (value.codeUnitAt(i) == 0x2B || value.codeUnitAt(i) == 0x2D)) {
    i++;
  }
  final whole = i;
  while (i < length && digit(value.codeUnitAt(i))) {
    i++;
  }
  final wholeDigits = i - whole;
  var fractionDigits = 0;
  if (i < length && value.codeUnitAt(i) == 0x2E) {
    i++;
    final fraction = i;
    while (i < length && digit(value.codeUnitAt(i))) {
      i++;
    }
    fractionDigits = i - fraction;
  }
  if (wholeDigits == 0 && fractionDigits == 0) {
    return null;
  }
  if (i < length &&
      (value.codeUnitAt(i) == 0x45 || value.codeUnitAt(i) == 0x65)) {
    var j = i + 1;
    if (j < length &&
        (value.codeUnitAt(j) == 0x2B || value.codeUnitAt(j) == 0x2D)) {
      j++;
    }
    final exponent = j;
    while (j < length && digit(value.codeUnitAt(j))) {
      j++;
    }
    // An `e` without digits is not part of the number, so the string is
    // not numeric (what follows the number may only be white space).
    if (j == exponent) {
      return null;
    }
    i = j;
  }
  final end = i;
  while (i < length && space(value.codeUnitAt(i))) {
    i++;
  }
  return i == length ? value.substring(start, end) : null;
}

/// PHP 8's `==` between two numbers: two ints exactly, anything else as
/// floats (`9007199254740993 == 9007199254740992.0` is true).
bool phpNumbersEqual(num a, num b) =>
    a is int && b is int ? a == b : a.toDouble() == b.toDouble();

/// A string as PHP 8's `==` reads it, read once to be compared with many
/// others: its number ([phpNumeric]) and whether PHP marks it as an
/// integer that overflowed 64 bits.
///
/// Two numeric strings are compared as numbers, except where the numbers
/// cannot tell them apart (`zendi_smart_streq`): an overflowed integer
/// equals no integer that fits, two overflowed integers of one float value
/// are equal only as the same text (`'99999999999999999998'` is not
/// `'99999999999999999999'`), and so are two infinities (`'1e999'` is not
/// `'2e999'`). Against a string PHP does not mark the float values decide:
/// `'1e20'` is `'99999999999999999999'`.
///
/// What PHP marks (`_is_numeric_string_ex`): a number with twenty or more
/// integer digits after its leading zeros, with or without a fraction or
/// an exponent (`'10000000000000000000.0'` is marked, so it is not
/// `'10000000000000000000'`); an integer of nineteen digits beyond the
/// 64-bit range; and the smallest integer when white space follows it
/// (`'-9223372036854775808 '`), which PHP compares to the end of the
/// string.
final class PhpLooseString {
  /// [text] as PHP's `==` reads it.
  factory PhpLooseString(String text) {
    final number = phpNumeric(text);
    if (number == null) {
      return PhpLooseString._(text, null, null, beyond: false);
    }
    final length = text.length;
    var i = 0;
    while (i < length && _space(text.codeUnitAt(i))) {
      i++;
    }
    if (i < length &&
        (text.codeUnitAt(i) == 0x2B || text.codeUnitAt(i) == 0x2D)) {
      i++;
    }
    while (i < length && text.codeUnitAt(i) == 0x30) {
      i++;
    }
    final first = i;
    while (i < length && _digit(text.codeUnitAt(i))) {
      i++;
    }
    final digits = i - first;
    final next = i < length ? text.codeUnitAt(i) : 0;
    final beyond =
        digits >= _digitsOfOverflow ||
        next != 0x2E && // .
            next != 0x45 && // E
            next != 0x65 && // e
            (number is double || (number == _smallest && i < length));
    return PhpLooseString._(
      text,
      beyond ? number.toDouble() : number,
      number,
      beyond: beyond,
    );
  }

  PhpLooseString._(this.text, this.number, this._read, {required this._beyond});

  // PHP's MAX_LENGTH_OF_LONG on 64 bits.
  static const int _digitsOfOverflow = 20;
  static const int _smallest = -0x8000000000000000;

  static bool _space(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0D);
  static bool _digit(int c) => c >= 0x30 && c <= 0x39;

  /// The string itself.
  final String text;

  /// Its number when it is numeric: as [phpNumeric], a float when PHP
  /// marks it as overflowed.
  final num? number;

  // As [phpNumeric] reads it, which is how a number is compared with it.
  final num? _read;

  final bool _beyond;

  /// PHP 8's `==` with the string [other].
  bool equals(String other) => equalsLoose(PhpLooseString(other));

  /// PHP 8's `==` with [other].
  bool equalsLoose(PhpLooseString other) {
    final (x, y) = (number, other.number);
    if (x == null || y == null) {
      return text == other.text;
    }
    if (x is int && y is int) {
      return x == y;
    }
    if (x is int) {
      return !other._beyond && x.toDouble() == y;
    }
    if (y is int) {
      return !_beyond && x == y.toDouble();
    }
    if (x == y && ((_beyond && other._beyond) || x.isInfinite)) {
      return text == other.text;
    }
    return x == y;
  }
}

/// PHP's truthiness of an input value: `''`, `'0'`, `0`, `0.0` and an
/// empty list or map are false.
bool phpTruthy(Object? value) => switch (value) {
  null || false || '' || '0' => false,
  num() => value != 0,
  List<Object?>() => value.isNotEmpty,
  Map<Object?, Object?>() => value.isNotEmpty,
  _ => true,
};

/// A number as PHP's `(string)` writes it: an int in full, a float with
/// the `precision` setting's 14 significant digits (`zend_gcvt`), so `1.0`
/// is `'1'`, `0.1 + 0.2` is `'0.3'`, `-0.0` is `'-0'`, `1e14` is
/// `'1.0E+14'` and `1e-5` is `'1.0E-5'`. Zeros at the end of the digits
/// are dropped, but for one kind of float, where PHP keeps them:
/// `100000000000005.0` is `'1.0000000000000E+14'` (see [_significant14]).
///
/// Checked against PHP 8.4 over 27 000 doubles
/// (`test/validation/php_float_string_rows_test.dart`).
String phpNumberString(num value) => switch (value) {
  final int i => '$i',
  final double d => _phpFloatString(d),
};

String _phpFloatString(double value) {
  if (value.isNaN) {
    return 'NAN';
  }
  if (value.isInfinite) {
    return value > 0 ? 'INF' : '-INF';
  }
  if (value == 0) {
    return value.isNegative ? '-0' : '0';
  }
  final (digits, point) = _significant14(value.abs());
  final sign = value < 0 ? '-' : '';
  // zend_gcvt: `point` is where the decimal point falls in the digits
  // (0.digits × 10^point); outside -3..14 the form is exponential.
  if (point < -3 || point > 14) {
    final exponent = point - 1;
    final fraction = digits.length > 1 ? digits.substring(1) : '0';
    return '$sign${digits[0]}.${fraction}E${exponent < 0 ? '-' : '+'}'
        '${exponent.abs()}';
  }
  if (point <= 0) {
    return '${sign}0.${'0' * -point}$digits';
  }
  if (digits.length <= point) {
    return '$sign$digits${'0' * (point - digits.length)}';
  }
  return '$sign${digits.substring(0, point)}.${digits.substring(point)}';
}

/// [value] (positive, finite) rounded to 14 significant digits, half to
/// even as `zend_dtoa` rounds an exact tie, trailing zeros dropped; and
/// the position of the decimal point (`value` = 0.digits × 10^point).
///
/// The zeros stay in one case, as in PHP: an integer of 15 digits whose
/// last digit is 5 and whose 14th is even, so the tie is rounded down.
/// `zend_dtoa` (mode 2) first tries floating-point arithmetic, which
/// gives up on a digit too close to a half; an integer below 10^15 then
/// takes the "small integer" path, which stops after the 14th digit
/// without dropping the zeros it wrote (`zend_strtod.c` at php-8.4.28,
/// from line 4079); every other float is rounded where they are dropped.
(String, int) _significant14(double value) {
  // The shortest digits that read back as [value]: when there are 14 or
  // fewer, rounding the exact value to 14 digits gives them too, for a
  // normal float (a subnormal one has too few bits: 5e-324 is
  // 4.9406564584125E-324).
  if (value >= 2.2250738585072014e-308) {
    final shortest = value.toStringAsExponential();
    final e = shortest.indexOf('e');
    final mantissa = shortest.substring(0, e).replaceFirst('.', '');
    if (mantissa.length <= 14) {
      return (_trimZeros(mantissa), int.parse(shortest.substring(e + 1)) + 1);
    }
  }
  // Otherwise the exact decimal expansion: value = m × 2^k exactly.
  final bits = (ByteData(8)..setFloat64(0, value)).getUint64(0);
  final biased = (bits >> 52) & 0x7ff;
  final fraction = bits & ((1 << 52) - 1);
  final m = BigInt.from(biased == 0 ? fraction : fraction | (1 << 52));
  final k = biased == 0 ? -1074 : biased - 1075;
  final (exact, scale) = k >= 0
      ? (m << k, 0)
      : (m * BigInt.from(5).pow(-k), -k);
  final text = exact.toString();
  var point = text.length - scale;
  var kept = BigInt.parse(text.substring(0, 14));
  final rest = text.substring(14);
  final half = rest.codeUnitAt(0) - 0x30;
  final beyond = rest.substring(1).split('').any((d) => d != '0');
  if (point == 15 && half == 5 && !beyond && kept.isEven) {
    // Exactly `kept` and a 5, 15 digits before the point: the integer
    // whose tie is rounded down. All 14 digits, zeros included.
    return (kept.toString(), point);
  }
  if (half > 5 || (half == 5 && (beyond || kept.isOdd))) {
    kept += BigInt.one;
  }
  var digits = kept.toString();
  if (digits.length > 14) {
    digits = digits.substring(0, 14);
    point++;
  }
  return (_trimZeros(digits), point);
}

String _trimZeros(String digits) {
  var end = digits.length;
  while (end > 1 && digits.codeUnitAt(end - 1) == 0x30) {
    end--;
  }
  return digits.substring(0, end);
}

/// PHP's `(string)` of a scalar input value: `true` is `'1'`, `false` and
/// `null` are `''`. Null for a list or map (PHP warns and writes `Array`).
String? phpStringForm(Object? value) => switch (value) {
  null || false => '',
  true => '1',
  final num n => phpNumberString(n),
  final String s => s,
  _ => null,
};

/// [phpStringForm] with all the digits of a number, where PHP writes 14: what
/// an input reads as when text is asked for.
String? phpTextOfInput(Object? value) => switch (value) {
  final double number when number.abs() < 1e15 && number % 1 == 0 =>
    '${number.toInt()}',
  final num number => '$number',
  _ => phpStringForm(value),
};

bool _isArray(Object? value) =>
    value is List<Object?> || value is Map<Object?, Object?>;

bool _isEmptyArray(Object? value) => switch (value) {
  final List<Object?> list => list.isEmpty,
  final Map<Object?, Object?> map => map.isEmpty,
  _ => false,
};

// A value that is none of null, a bool, a number, a string, a list or a
// map: a PHP object (an uploaded file). A record is left out: it is a
// value without an identity of its own.
bool _isObject(Object? value) =>
    value != null &&
    value is! bool &&
    value is! num &&
    value is! String &&
    value is! Record &&
    !_isArray(value);

/// PHP 8's `==` between two input values:
/// - a bool against anything compares truthiness;
/// - null against a string is `'' == string`, against anything else
///   truthiness;
/// - numbers and numeric strings compare as numbers, two strings whose
///   numbers are too large to tell them apart as text ([PhpLooseString]);
/// - a number against a non-numeric string compares the number's string;
/// - two other strings compare as text;
/// - two arrays compare key by key, loosely; an array against a number or
///   a string is never equal;
/// - an object equals itself (the same instance). Two instances are never
///   equal here, where PHP compares the properties of two objects of one
///   class.
bool phpLooseEquals(Object? a, Object? b) {
  if (a is bool || b is bool) {
    return phpTruthy(a) == phpTruthy(b);
  }
  if (a == null && b == null) {
    return true;
  }
  if (a == null || b == null) {
    final other = a ?? b;
    return other is String ? other.isEmpty : !phpTruthy(other);
  }
  if (a is num && b is num) {
    return phpNumbersEqual(a, b);
  }
  if (a is String && b is String) {
    return PhpLooseString(a).equals(b);
  }
  if (a is num && b is String) {
    final y = phpNumeric(b);
    return y != null ? phpNumbersEqual(a, y) : phpNumberString(a) == b;
  }
  if (a is String && b is num) {
    return phpLooseEquals(b, a);
  }
  if (_isArray(a) && _isArray(b)) {
    return _arraysEqual(a, b, strict: false);
  }
  return _isObject(a) && identical(a, b);
}

/// PHP's `===` between two input values: the same type and value; arrays
/// with the same keys in the same order and identical values; an object
/// only itself (the same instance).
bool phpIdentical(Object? a, Object? b) => switch ((a, b)) {
  (null, null) => true,
  (final bool x, final bool y) => x == y,
  (final int x, final int y) => x == y,
  (final double x, final double y) => x == y,
  (final String x, final String y) => x == y,
  (final Object x, final Object y) when _isArray(x) && _isArray(y) =>
    _arraysEqual(x, y, strict: true),
  _ => _isObject(a) && identical(a, b),
};

/// Whether the arrays [a] and [b] have the same keys and, at each key,
/// values that are equal: with [strict] by [phpIdentical], the keys in the
/// same order too; otherwise by [phpLooseEquals].
///
/// Two arrays are compared on a stack of the function's own, so the depth
/// of the comparison is not the call stack's: arrays nested tens of
/// thousands of levels deep are compared like any other. Memory is then
/// the only bound: each pair being compared holds the entries of its two
/// arrays with their keys as text, some 600 to 800 bytes for two lists of
/// one element (measured on a chain of 1 000 000 lists).
///
/// A pair of arrays met again inside itself is not compared again and
/// decides nothing: the two are equal unless they differ somewhere else.
/// Only a value that contains itself gives one; a request body cannot,
/// and Laravel defines no answer to follow there. A pair met twice side by
/// side is compared twice, as it always was ([OpenPairs] has what that
/// costs now).
bool _arraysEqual(Object a, Object b, {required bool strict}) {
  // The pairs of arrays being compared, the outermost first.
  final stack = <_ArrayPair>[];
  // The same pairs by instance, to know one met again inside itself.
  final open = OpenPairs();

  // Whether the arrays [x] and [y] can still be equal: false when their
  // sizes differ. Otherwise they go on the stack, their entries still to
  // compare.
  bool enter(Object x, Object y) {
    final pair = _ArrayPair(_entries(x), _entries(y));
    if (pair.left.length != pair.right.length) {
      return false;
    }
    if (pair.left.isNotEmpty && open.enter(x, y)) {
      stack.add(pair);
    }
    return true;
  }

  if (!enter(a, b)) {
    return false;
  }
  while (stack.isNotEmpty) {
    final pair = stack.last;
    final entries = pair.entries;
    if (!entries.moveNext()) {
      open.leave();
      stack.removeLast();
      continue;
    }
    final MapEntry(:key, value: x) = entries.current;
    if (strict) {
      // The same key at the same place: the two are the same size, so the
      // other has a key here.
      final keys = pair.rightKeys..moveNext();
      if (keys.current != key) {
        return false;
      }
    } else if (!pair.right.containsKey(key)) {
      return false;
    }
    final y = pair.right[key];
    if (x != null && y != null && _isArray(x) && _isArray(y)) {
      if (!enter(x, y)) {
        return false;
      }
    } else if (!(strict ? phpIdentical(x, y) : phpLooseEquals(x, y))) {
      // Not two arrays: neither function comes back here.
      return false;
    }
  }
  return true;
}

// Two arrays that [_arraysEqual] is comparing entry by entry: their
// entries, the keys as text.
final class _ArrayPair {
  _ArrayPair(this.left, this.right)
    : entries = left.entries.iterator,
      rightKeys = right.keys.iterator;

  final Map<String, Object?> left;
  final Map<String, Object?> right;

  // How far the comparison is: in the entries of [left] and, where the
  // order counts, in the keys of [right].
  final Iterator<MapEntry<String, Object?>> entries;
  final Iterator<String> rightKeys;
}

/// The pairs of lists or maps a comparison is inside of, by instance: what
/// tells a pair met again inside itself, which only a value that contains
/// itself gives.
///
/// Ordinary input is a few levels deep, so the open pairs are searched one
/// by one while there are at most [_searched]. Once there are more they are
/// kept in a set as well, for the rest of the comparison, so that a list
/// or map opened below many others costs no more than one opened below a
/// few more than that.
///
/// Either way the cost is paid for every list or map opened, by how many
/// are open then, not for its entries. Measured in a compiled binary on
/// 20 000 lists of one element, 1.65 ms with the comparison as it was:
/// the same with one pair open above them, 1.8 ms with 3, 2.1 ms with 7,
/// 2.4 ms with 11, 2.7 ms with 15, and 3.9 to 4.1 ms with 16 or more,
/// where the set is kept. A value that holds one list in many places is
/// compared once for each place, as it always was, and pays this each
/// time: lists of twice the list before took 1.6 to 2 times as long as
/// they did up to 16 levels, about 3 times beyond (4 under `dart run`).
final class OpenPairs {
  static const int _searched = 16;

  // The two sides of each pair, the outermost first.
  final List<Object> _left = [];
  final List<Object> _right = [];
  Set<_Pair>? _set;

  /// Opens the pair of [left] and [right] unless it is open already, and
  /// says whether it opened it.
  bool enter(Object left, Object right) {
    final set = _set;
    if (set != null) {
      if (!set.add(_Pair(left, right))) {
        return false;
      }
    } else {
      for (var i = _left.length - 1; i >= 0; i--) {
        if (identical(_left[i], left) && identical(_right[i], right)) {
          return false;
        }
      }
      if (_left.length == _searched) {
        _set = {
          for (var i = 0; i < _left.length; i++) _Pair(_left[i], _right[i]),
          _Pair(left, right),
        };
      }
    }
    _left.add(left);
    _right.add(right);
    return true;
  }

  /// Closes the pair opened last.
  void leave() {
    final left = _left.removeLast();
    final right = _right.removeLast();
    _set?.remove(_Pair(left, right));
  }
}

// Two instances as one key: equal to another pair of the same two.
final class _Pair {
  const _Pair(this.left, this.right);

  final Object left;
  final Object right;

  @override
  bool operator ==(Object other) =>
      other is _Pair &&
      identical(left, other.left) &&
      identical(right, other.right);

  @override
  int get hashCode =>
      Object.hash(identityHashCode(left), identityHashCode(right));
}

Map<String, Object?> _entries(Object? array) => switch (array) {
  final List<Object?> list => {
    for (var i = 0; i < list.length; i++) '$i': list[i],
  },
  final Map<Object?, Object?> map => {
    for (final MapEntry(:key, :value) in map.entries) '$key': value,
  },
  _ => const {},
};

/// [value] in Unicode simple case folding (the entries of status C and S of
/// `CaseFolding.txt`, [tryCaseFold]), so two strings are equal when PCRE's
/// `/iu` would match one with the other: `ſ` is `s`, the Kelvin sign is
/// `k`, `ß` stays `ß` (never `ss`), and the Turkish `ı` and `İ` stay what
/// they are (neither is `i`). `null` for text with an unpaired surrogate:
/// it is no UTF-8, and PCRE matches nothing with it.
String? phpCaseFold(String value) => tryCaseFold(value);

/// How many of a fixed set of input values equal a given one, by PHP's
/// `==`, `===` or a case-insensitive string comparison, each in constant
/// time: the values are counted by kind once, as the comparison rules
/// decide them ([phpLooseEquals], [phpIdentical]).
final class PhpValueIndex {
  /// An index of [values].
  PhpValueIndex(Iterable<Object?> values) {
    values.forEach(add);
  }

  int _truthy = 0;
  int _falsy = 0;
  int _nulls = 0;
  int _trueBools = 0;
  int _falseBools = 0;
  int _emptyArrays = 0;
  int _nans = 0;
  final _NumberCounts _numbers = _NumberCounts();
  final _Counts<String> _strings = _Counts();
  // The numeric strings again, by what [PhpLooseString] compares two of
  // them by: those within reach, and those marked as overflowed.
  final _NumberCounts _exactStrings = _NumberCounts();
  final _NumberCounts _beyondStrings = _NumberCounts();
  final List<Object?> _arrays = [];
  // By instance, not by `==`: a class may define `==` as it likes, and
  // PHP's `===` of two objects asks for the same instance.
  final Map<Object, int> _objects = Map.identity();
  _Counts<String>? _folded;
  final List<Object?> _values = [];

  /// Counts [value] too.
  void add(Object? value) {
    _values.add(value);
    if (_folded case final folded?) {
      _fold(value, folded);
    }
    phpTruthy(value) ? _truthy++ : _falsy++;
    switch (value) {
      case null:
        _nulls++;
      case true:
        _trueBools++;
      case false:
        _falseBools++;
      case final num n:
        // NaN equals nothing, itself included.
        n.isNaN ? _nans++ : _numbers.add(n);
      case final String s:
        _strings.add(s);
        final loose = PhpLooseString(s);
        if (loose._read case final number?) {
          (loose._beyond ? _beyondStrings : _exactStrings).add(number);
        }
      default:
        if (_isEmptyArray(value)) {
          _emptyArrays++;
        } else if (_isObject(value)) {
          // Counted by instance: scanning a list of them for every item
          // took time quadratic in their number.
          _objects[value] = (_objects[value] ?? 0) + 1;
        } else if (_isArray(value)) {
          _arrays.add(value);
        }
      // Anything else (a record) equals nothing, itself included, and is
      // kept nowhere: among [_arrays] each one was scanned against all the
      // others, in time quadratic in their number.
    }
  }

  /// How many of the values `==` [value].
  int loose(Object? value) => switch (value) {
    final bool b => b ? _truthy : _falsy,
    null =>
      _nulls + _falseBools + _strings[''] + _numbers.equal(0) + _emptyArrays,
    final num n =>
      (phpTruthy(n) ? _trueBools : _falseBools + _nulls) +
          _numbers.equal(n) +
          _exactStrings.equal(n) +
          _beyondStrings.equal(n) +
          // Any other number is written as a numeric string.
          (n.isFinite ? 0 : _strings[phpNumberString(n)]),
    final String s =>
      (phpTruthy(s) ? _trueBools : _falseBools) +
          (s.isEmpty ? _nulls : 0) +
          _equalsString(PhpLooseString(s)),
    _ when _isEmptyArray(value) => _falseBools + _nulls + _emptyArrays,
    _ when _isObject(value) => _trueBools + (_objects[value] ?? 0),
    _ when _isArray(value) =>
      _trueBools +
          _arrays.where((other) => phpLooseEquals(value, other)).length,
    // A record: true like any value that is not empty (so it equals
    // `true`, as `true` equals it), and nothing else.
    _ => _trueBools,
  };

  // How many of the numbers and the strings `==` the string [value].
  int _equalsString(PhpLooseString value) {
    if (value._read case final number?) {
      return _numbers.equal(number) + _numericStringsEqual(value);
    }
    final text = value.text;
    // A string that is no number equals the same string, and a number that
    // is written as that string.
    return _strings[text] +
        switch (text) {
          'INF' => _numbers._doubles[double.infinity],
          '-INF' => _numbers._doubles[double.negativeInfinity],
          'NAN' => _nans,
          _ => 0,
        };
  }

  // How many of the numeric strings `==` the numeric string [value], as
  // [PhpLooseString.equalsLoose] decides for each.
  int _numericStringsEqual(PhpLooseString value) {
    final number = value.number!;
    if (number is double && number.isInfinite) {
      return _strings[value.text];
    }
    if (!value._beyond) {
      return _exactStrings.equal(number) +
          (number is double ? _beyondStrings.equal(number) : 0);
    }
    return _exactStrings._doubles[number.toDouble()] + _strings[value.text];
  }

  /// How many of the values `===` [value].
  int identical(Object? value) => switch (value) {
    null => _nulls,
    final bool b => b ? _trueBools : _falseBools,
    final int i => _numbers._ints[i],
    // `-0.0` is identical to `0.0`, as in PHP, and NaN to nothing.
    final double d => _numbers._doubles[d],
    final String s => _strings[s],
    _ when _isEmptyArray(value) => _emptyArrays,
    _ when _isObject(value) => _objects[value] ?? 0,
    _ when _isArray(value) =>
      _arrays.where((other) => phpIdentical(value, other)).length,
    // A record is identical to nothing.
    _ => 0,
  };

  /// How many of the values, as PHP writes them in a string, equal
  /// [value] ignoring case (`preg_grep('/^value$/iu')`): the same text in
  /// simple case folding ([phpCaseFold]), or that text with one line feed
  /// after it, as PCRE's `$` also matches before a last line feed: `a`
  /// takes `a` and a line feed for equal, while that one does not take
  /// `a`, nor `a` the text with two line feeds. Lists and maps are never
  /// equal (PHP warns, and Laravel's request fails), nor is text with an
  /// unpaired surrogate.
  int caseInsensitive(String value) {
    final folded = _folded ??= () {
      final counts = _Counts<String>();
      for (final other in _values) {
        _fold(other, counts);
      }
      return counts;
    }();
    final key = phpCaseFold(value);
    // Two lookups, whatever the number of values.
    return key == null ? 0 : folded[key] + folded['$key\n'];
  }

  static void _fold(Object? value, _Counts<String> counts) {
    if (phpStringForm(value) case final form?) {
      if (phpCaseFold(form) case final key?) {
        counts.add(key);
      }
    }
  }
}

// How often each key was counted. The client writes them, and may choose many
// that want the same places of a map: past a few, the places are secret.
final class _Counts<K extends Object> {
  static const int _few = 128;

  Map<K, _Count> _counts = HashMap();
  bool _secret = false;

  void add(K key) {
    _counts.putIfAbsent(key, _Count.new).times++;
    if (!_secret && _counts.length > _few) {
      _counts = HashMap(hashCode: secretHash)..addAll(_counts);
      _secret = true;
    }
  }

  int operator [](K key) => _counts[key]?.times ?? 0;
}

final class _Count {
  int times = 0;
}

/// How many of a set of numbers equal one by PHP 8's `==`
/// ([phpNumbersEqual]): an int against the ints exactly and against the
/// floats as a float; a float against the floats and the ints as floats.
/// Dart's `==` between an int and a double is exact, and an int beyond
/// 2^53 is no double, so neither a `Map<num, int>` nor `==` will do.
final class _NumberCounts {
  final _Counts<int> _ints = _Counts();
  final _Counts<double> _doubles = _Counts();
  // The ints beyond 2^53, as floats: several of them are one float.
  final _Counts<double> _rounded = _Counts();

  static const int _mostExact = 1 << 53;

  void add(num value) {
    switch (value) {
      case final int i:
        _ints.add(i);
        if (i > _mostExact || i < -_mostExact) {
          _rounded.add(i.toDouble());
        }
      case final double d:
        _doubles.add(d);
    }
  }

  int equal(num value) => switch (value) {
    final int i => _ints[i] + _doubles[i.toDouble()],
    final double d => _doubles[d] + _intsEqual(d),
  };

  int _intsEqual(double d) {
    final size = d.abs();
    final exact = size <= _mostExact && d == d.truncateToDouble();
    // 2^53 + 1 is rounded to 2^53.
    return (exact ? _ints[d.toInt()] : 0) +
        (size >= _mostExact ? _rounded[d] : 0);
  }
}
