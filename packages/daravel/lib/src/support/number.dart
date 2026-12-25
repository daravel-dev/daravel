/// Laravel's `Illuminate\Support\Number` for the `en` and `id` locales,
/// with ICU's output (separators, half-even rounding, currency symbols and
/// spacing) checked against Laravel 12:
///
/// ```dart
/// Number.format(1234567.891, precision: 2);          // 1,234,567.89
/// Number.fileSize(5 * 1024 * 1024);                  // 5 MB
/// Number.abbreviate(1230000, precision: 2);          // 1.23M
/// Number.currency(150000, code: 'IDR', locale: 'id'); // Rp 150.000,00
/// Number.ordinal(22);                                // 22nd
/// ```
abstract final class Number {
  static String _locale = 'en';
  static String _currency = 'USD';

  /// The default locale (`Number::useLocale`): `en` or `id`. It holds for
  /// the whole isolate, every request it serves included, as Laravel's does
  /// for a PHP process: set it at boot (a provider); for one request, pass
  /// `locale:` to the call instead.
  static void useLocale(String locale) => _locale = _localeOf(locale);

  /// The default currency of [currency] (`Number::useCurrency`), for the
  /// whole isolate like [useLocale]: per request, pass `code:`.
  static void useCurrency(String code) => _currency = code.toUpperCase();

  /// The locale [Number] formats with by default.
  static String get defaultLocale => _locale;

  /// The currency [Number.currency] uses by default.
  static String get defaultCurrency => _currency;

  /// Grouped decimal: up to three fraction digits, [precision] exactly, or up
  /// to [maxPrecision].
  static String format(
    num value, {
    int? precision,
    int? maxPrecision,
    String? locale,
  }) => _decimal(
    value,
    minFraction: maxPrecision != null ? 0 : (precision ?? 0),
    maxFraction: maxPrecision ?? precision ?? 3,
    locale: _localeOf(locale),
  );

  /// `66.666` → `67%` (`Number::percentage`).
  static String percentage(
    num value, {
    int precision = 0,
    int? maxPrecision,
    String? locale,
  }) =>
      '${_decimal(value, minFraction: maxPrecision != null ? 0 : precision, maxFraction: maxPrecision ?? precision, locale: _localeOf(locale))}%';

  /// `150000` with `code: 'IDR'` → `IDR 150,000.00` (`en`) or
  /// `Rp 150.000,00` (`id`), as ICU writes them (the space is U+00A0).
  static String currency(
    num value, {
    String? code,
    String? locale,
    int? precision,
  }) {
    final loc = _localeOf(locale);
    final currencyCode = (code ?? _currency).toUpperCase();
    final digits = precision ?? (_noDecimals.contains(currencyCode) ? 0 : 2);
    final symbol = _symbols[loc]?[currencyCode] ?? currencyCode;
    final amount = _decimal(
      value,
      minFraction: digits,
      maxFraction: digits,
      locale: loc,
    );
    final space =
        value.isFinite && RegExp(r'\p{L}$', unicode: true).hasMatch(symbol)
        ? ' '
        : '';
    return amount.startsWith('-')
        ? '-$symbol$space${amount.substring(1)}'
        : '$symbol$space$amount';
  }

  /// `5242880` → `5 MB` (`Number::fileSize`, 1024-based; a value above 0.9
  /// of the next unit moves to it).
  static String fileSize(num bytes, {int precision = 0, int? maxPrecision}) {
    var value = bytes.toDouble();
    var unit = 0;
    while (value.abs() / 1024 > 0.9 && unit < _fileUnits.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${format(value, precision: precision, maxPrecision: maxPrecision)} '
        '${_fileUnits[unit]}';
  }

  /// `1500` → `2K`, `1230000` with `precision: 2` → `1.23M`.
  static String abbreviate(num value, {int precision = 0, int? maxPrecision}) =>
      _summarize(value, precision, maxPrecision, _short);

  /// `1500` → `2 thousand` (`Number::forHumans`).
  static String forHumans(
    num value, {
    int precision = 0,
    int? maxPrecision,
    bool abbreviate = false,
  }) => _summarize(value, precision, maxPrecision, abbreviate ? _short : _long);

  /// `1` → `1st`, `22` → `22nd`, `111` → `111th` (`en`); `ke-1` (`id`).
  static String ordinal(int value, {String? locale}) {
    final loc = _localeOf(locale);
    final number = format(value, locale: loc);
    if (loc == 'id') {
      return 'ke-$number';
    }
    // Not `value.abs()`: the smallest int has no positive counterpart.
    final lastTwo = value.remainder(100).abs();
    final suffix = lastTwo >= 11 && lastTwo <= 13
        ? 'th'
        : switch (lastTwo % 10) {
            1 => 'st',
            2 => 'nd',
            3 => 'rd',
            _ => 'th',
          };
    return '$number$suffix';
  }

  /// [value] limited to [min]..[max] (`Number::clamp`); [max] when [min] is
  /// above it.
  static num clamp(num value, num min, num max) {
    final raised = value < min ? min : value;
    return raised > max ? max : raised;
  }

  // -------------------------------------------------------------------------

  static const List<String> _fileUnits = [
    'B',
    'KB',
    'MB',
    'GB',
    'TB',
    'PB',
    'EB',
    'ZB',
    'YB',
  ];

  static const Map<int, String> _short = {
    3: 'K',
    6: 'M',
    9: 'B',
    12: 'T',
    15: 'Q',
  };
  static const Map<int, String> _long = {
    3: ' thousand',
    6: ' million',
    9: ' billion',
    12: ' trillion',
    15: ' quadrillion',
  };

  /// ICU symbols; any other currency is written as its code.
  static const Map<String, Map<String, String>> _symbols = {
    'en': {'USD': r'$', 'EUR': '€', 'GBP': '£', 'JPY': '¥'},
    'id': {'USD': r'US$', 'EUR': '€', 'GBP': '£', 'JPY': 'JP¥', 'IDR': 'Rp'},
  };
  static const Set<String> _noDecimals = {'JPY', 'KRW', 'VND'};

  static String _localeOf(String? locale) {
    final value = (locale ?? _locale).toLowerCase();
    final language = value.split(RegExp('[-_]')).first;
    if (language == 'en' || language == 'id') {
      return language;
    }
    throw ArgumentError.value(locale, 'locale', 'Number supports en and id');
  }

  /// Laravel's `summarize`, including its quirks (`999999` → `1,000K`).
  static String _summarize(
    num value,
    int precision,
    int? maxPrecision,
    Map<int, String> units,
  ) {
    if (value == 0) {
      return precision > 0
          ? format(0, precision: precision, maxPrecision: maxPrecision)
          : '0';
    }
    if (!value.isFinite) {
      return format(value);
    }
    if (value < 0) {
      return '-${_summarize(-value.toDouble(), precision, maxPrecision, units)}';
    }
    if (value >= 1e15) {
      return '${_summarize(value / 1e15, precision, maxPrecision, units)}'
          '${units[15]}';
    }
    // floor(log10(value)) without floating error at exact powers of ten.
    final exponent = value >= 1 ? value.floor().toString().length - 1 : 0;
    final display = exponent - exponent % 3;
    final scaled = value / _pow10(display);
    return '${format(scaled, precision: precision, maxPrecision: maxPrecision)}'
            '${units[display] ?? ''}'
        .trim();
  }

  static int _pow10(int exponent) {
    var result = 1;
    for (var i = 0; i < exponent; i++) {
      result *= 10;
    }
    return result;
  }

  /// ICU decimal formatting: half-even rounding to [maxFraction] digits,
  /// trailing zeros dropped down to [minFraction], groups of three. An `int`
  /// is written digit by digit, whatever its size.
  static String _decimal(
    num value, {
    required int minFraction,
    required int maxFraction,
    required String locale,
  }) {
    if (!value.isFinite) {
      return value.isNaN ? 'NaN' : (value < 0 ? '-∞' : '∞');
    }
    final (group, point) = locale == 'id' ? ('.', ',') : (',', '.');
    var (integerDigits, fraction) = switch (value) {
      int() => (value < 0 ? '$value'.substring(1) : '$value', ''),
      double() => _rounded(value.abs(), maxFraction < 0 ? 0 : maxFraction),
    };
    var end = fraction.length;
    while (end > 0 && fraction.codeUnitAt(end - 1) == 0x30) {
      end--;
    }
    final negative = value < 0 && (end > 0 || integerDigits != '0');
    fraction = fraction.substring(0, end).padRight(minFraction, '0');
    final grouped = StringBuffer();
    for (var i = 0; i < integerDigits.length; i++) {
      if (i > 0 && (integerDigits.length - i) % 3 == 0) {
        grouped.write(group);
      }
      grouped.write(integerDigits[i]);
    }
    return '${negative ? '-' : ''}$grouped'
        '${fraction.isEmpty ? '' : '$point$fraction'}';
  }

  /// The digits of [value] (finite, not negative) before and after its
  /// decimal point, rounded half to even to [places] digits after it.
  static (String, String) _rounded(double value, int places) {
    if (places < 10) {
      final factor = _pow10(places);
      final scaled = value * factor;
      // Below 2^40 the product is off by less than 2^-11, so arithmetic
      // decides unless the rest is about a half.
      if (scaled < 1 << 40) {
        var whole = scaled.floor();
        final rest = scaled - whole;
        if ((rest - 0.5).abs() > 1 / 1024) {
          if (rest > 0.5) {
            whole++;
          }
          return (
            (whole ~/ factor).toString(),
            places == 0 ? '' : '${whole % factor}'.padLeft(places, '0'),
          );
        }
      }
    }
    // By the shortest decimal that names the double, as ICU: 17.775 is a
    // tie at two places, though 17.775 * 100 is 1777.4999999999998.
    final text = value.toString(); // 1234.5, 1.5e+300, 1e-7
    final e = text.indexOf('e');
    final mantissa = e == -1 ? text : text.substring(0, e);
    final dot = mantissa.indexOf('.');
    var digits = mantissa.replaceFirst('.', '');
    // How many of the digits stand before the decimal point.
    var point =
        (dot == -1 ? mantissa.length : dot) +
        (e == -1 ? 0 : int.parse(text.substring(e + 1)));
    if (point < 1) {
      digits = '0' * (1 - point) + digits;
      point = 1;
    }
    digits = digits.padRight(point, '0');
    final kept = point + places;
    if (digits.length > kept) {
      final rest = digits
          .substring(kept)
          .replaceFirst(RegExp(r'0+$'), '')
          .compareTo('5');
      var whole = BigInt.parse(digits.substring(0, kept));
      if (rest > 0 || (rest == 0 && whole.isOdd)) {
        whole += BigInt.one;
      }
      digits = whole.toString().padLeft(kept, '0');
      point = digits.length - places;
    }
    return (digits.substring(0, point), digits.substring(point));
  }
}

/// `5242880.toFileSize()`, `1500.abbreviate()`.
extension DaravelNumber on num {
  /// The number as a file size: `1536.toFileSize()` is `2 KB`.
  String toFileSize({int precision = 0}) =>
      Number.fileSize(this, precision: precision);

  /// The number abbreviated: `1200.abbreviate()` is `1K`.
  String abbreviate({int precision = 0}) =>
      Number.abbreviate(this, precision: precision);

  /// The number as money in [code] (the default currency).
  String toCurrency({String? code, String? locale}) =>
      Number.currency(this, code: code, locale: locale);
}

/// `22.ordinal()` → `22nd`.
extension DaravelOrdinal on int {
  /// The number as an ordinal: `1st`, `2nd`.
  String ordinal({String? locale}) => Number.ordinal(this, locale: locale);
}
