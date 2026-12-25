import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// Large numbers, many digits, ties, and what is no number. Expected values
// are Laravel 12's with ICU 74, captured with PHP 8.3, unless a test says
// otherwise.
void main() {
  const largest = 9223372036854775807;
  const smallest = -9223372036854775808;

  test('an int is written digit by digit', () {
    expect(Number.format(10000000000000000), '10,000,000,000,000,000');
    expect(Number.format(9007199254740993), '9,007,199,254,740,993');
    expect(Number.format(largest), '9,223,372,036,854,775,807');
    expect(Number.format(smallest), '-9,223,372,036,854,775,808');
    expect(
      Number.format(largest, precision: 2, locale: 'id'),
      '9.223.372.036.854.775.807,00',
    );
    expect(Number.ordinal(10000000000000000), '10,000,000,000,000,000th');
    // Laravel turns the amount into a double first: ...776,000.00.
    expect(Number.currency(largest), r'$9,223,372,036,854,775,807.00');
    expect(Number.currency(smallest), r'-$9,223,372,036,854,775,808.00');
    // Laravel leaves the suffix out for this one int.
    expect(Number.ordinal(smallest), '-9,223,372,036,854,775,808th');
  });

  test('a double is written by its shortest digits', () {
    expect(Number.format(1e16), '10,000,000,000,000,000');
    expect(
      Number.format(1.2345678901234567e19, precision: 2),
      '12,345,678,901,234,567,000.00',
    );
    expect(Number.format(1e21), '1,000,000,000,000,000,000,000');
    expect(Number.format(1.5e300), startsWith('1,500,000,000'));
    expect(Number.format(1.5e300), hasLength(401));
    expect(Number.format(1e-7), '0');
    expect(Number.format(1e-7, maxPrecision: 20), '0.0000001');
    expect(Number.format(5e-324, maxPrecision: 20), '0');
    expect(Number.format(0.1, precision: 25), '0.1000000000000000000000000');
    expect(
      Number.format(1 / 3, precision: 30),
      '0.333333333333333300000000000000',
    );
  });

  test('any precision', () {
    expect(Number.format(1.5, precision: 19), '1.5000000000000000000');
    expect(Number.format(1.5, precision: 64), '1.5${'0' * 63}');
    expect(Number.format(1.5, precision: 1000), '1.5${'0' * 999}');
    expect(Number.format(1.5, maxPrecision: 1000), '1.5');
  });

  test('a tie by the digits rounds to even', () {
    // 10.005 * 100 is 1000.5000000000001 and 17.775 * 100 is
    // 1777.4999999999998.
    expect(Number.format(10.005, precision: 2), '10.00');
    expect(Number.format(17.775, precision: 2), '17.78');
    expect(Number.format(128.205, precision: 2), '128.20');
    expect(Number.currency(17.775), r'$17.78');
    expect(Number.format(16.0085), '16.008');
    expect(Number.format(2.0015), '2.002');
    expect(Number.format(1.0005), '1');
    expect(Number.format(1.0015), '1.002');
    expect(Number.format(1.1235), '1.124');
    expect(Number.format(1.005, precision: 2), '1.00');
    expect(Number.format(1.115, precision: 2), '1.12');
    expect(Number.format(999.9995), '1,000');
  });

  test('NaN and infinity', () {
    expect(Number.format(double.nan), 'NaN');
    expect(Number.format(double.infinity, precision: 2), '∞');
    expect(Number.format(double.negativeInfinity), '-∞');
    expect(Number.percentage(double.nan), 'NaN%');
    expect(Number.currency(double.nan), r'$NaN');
    expect(Number.currency(double.negativeInfinity), r'-$∞');
    expect(Number.currency(double.infinity, code: 'IDR', locale: 'id'), 'Rp∞');
    expect(Number.fileSize(double.infinity), '∞ YB');
    expect(Number.fileSize(double.nan), 'NaN B');
    expect(Number.abbreviate(double.nan), 'NaN');
    // Laravel ends with a fatal error for these.
    expect(Number.abbreviate(double.infinity), '∞');
    expect(Number.forHumans(double.negativeInfinity), '-∞');
  });

  test('clamp gives the upper bound when the lower one is above it', () {
    expect(Number.clamp(3, 1, 5), 3);
    expect(Number.clamp(-2, 1, 5), 1);
    expect(Number.clamp(9, 1, 5), 5);
    expect(Number.clamp(0, 5, 1), 1);
    expect(Number.clamp(9, 5, 1), 1);
  });

  test('abbreviate at the ends of int', () {
    expect(Number.abbreviate(largest, precision: 2), '9.22KQ');
    expect(Number.abbreviate(smallest, precision: 2), '-9.22KQ');
    expect(Number.forHumans(largest), '9 thousand quadrillion');
    expect(Number.fileSize(smallest, precision: 2), '-8.00 EB');
  });
}
