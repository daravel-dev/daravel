import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

base class _Account extends Model {
  static final ModelDefinition<_Account> definition = ModelDefinition<_Account>(
    table: 'accounts',
    factory: _Account.new,
    fillable: ['balance'],
    timestamps: false,
    casts: {'balance': Cast.decimalString(2)},
  );
  @override
  ModelDefinition<_Account> get modelDefinition => definition;
}

/// An account whose accessor gives a text that the cast does not take.
final class _Endless extends _Account {
  @override
  R getAttr<R>(String key) => (key == 'balance' ? '1e1001' : 1) as R;
}

/// The judge: [text] as one whole number and the digits after its point.
(BigInt, int) _whole(String text) {
  final at = text.indexOf('.');
  final places = at < 0 ? 0 : text.length - at - 1;
  final digits = text.replaceAll(RegExp('[-+.]'), '');
  final value = BigInt.parse('0$digits');
  return (text.startsWith('-') ? -value : value, places);
}

/// [value] with [from] digits after the point, rounded half up at [to].
String _rounded(BigInt value, int from, int to) {
  final ten = BigInt.from(10);
  final cut = ten.pow(max(from - to, 0));
  final scaled = value.abs() * ten.pow(max(to - from, 0));
  var kept = scaled ~/ cut;
  if ((scaled % cut) * BigInt.two >= cut && cut > BigInt.one) {
    kept += BigInt.one;
  }
  final digits = '$kept'.padLeft(to + 1, '0');
  final whole = digits.substring(0, digits.length - to);
  final sign = value.isNegative && kept != BigInt.zero ? '-' : '';
  return to == 0
      ? '$sign$whole'
      : '$sign$whole.${digits.substring(whole.length)}';
}

/// Digits of which many are 9, 5 or 0: carries, halves and leading zeros.
String _digits(Random random, int most) => [
  for (var i = random.nextInt(most + 1); i > 0; i--)
    random.nextBool() ? '950'[random.nextInt(3)] : '${random.nextInt(10)}',
].join();

String _number(Random random) {
  final whole = _digits(random, 24), fraction = _digits(random, 8);
  final sign = const ['', '-', '+'][random.nextInt(3)];
  return whole.isEmpty && fraction.isEmpty
      ? '${sign}0'
      : '$sign$whole${fraction.isEmpty && random.nextBool() ? '' : '.$fraction'}';
}

void main() {
  test('Cast.decimalString rounds as whole numbers do', () {
    final random = Random(1350);
    for (var i = 0; i < 20000; i++) {
      final text = _number(random);
      final places = random.nextInt(7);
      final (value, from) = _whole(text);
      expect(
        Cast.decimalString(places).get(text),
        _rounded(value, from, places),
        reason: '"$text" with $places places',
      );
    }
  });

  test('and reads an exponent, as BigDecimal::of() does', () {
    for (final (text, expected) in [
      ('.5e3', '500.00'),
      ('1.25e1', '12.50'),
      ('12.5E-1', '1.25'),
      ('-5e-3', '-0.01'),
      ('4e-3', '0.00'),
      ('1e0002', '100.00'),
      ('0e1000', '0.00'),
      ('1e1000', '1${'0' * 1000}.00'),
    ]) {
      expect(Cast.decimalString(2).get(text), expected, reason: '"$text"');
    }
  });

  test('and refuses what is no number', () {
    for (final text in [
      '',
      '.',
      '-',
      '+.',
      '1.2.3',
      '1-2',
      '１',
      '1 2',
      'e5',
      '1e',
      '1e1001',
      '1e-1001',
      '1e99999999999999999999',
    ]) {
      expect(
        () => Cast.decimalString(2).get(text),
        throwsFormatException,
        reason: '"$text"',
      );
    }
  });

  test('a text of any length is read, not a StackOverflowError as a pattern '
      'ends in', () {
    final cast = Cast.decimalString(1);
    final zeros = '0' * 16000000;
    expect(cast.get('1e${zeros}3'), '1000.0');
    expect(cast.get('1e0000000003'), '1000.0');
    expect(cast.get('${zeros}7.5$zeros'), '7.5');
    expect(() => cast.get('1e${zeros}1001'), throwsFormatException);
    expect(() => cast.get('${zeros}7.5${zeros}x'), throwsFormatException);
  });

  test('a number of many digits costs its length', () async {
    final cast = Cast.decimalString(2);
    for (final digit in ['7', '9']) {
      await expectLinear(1 << 17, (n) {
        final text = '${digit * n}.995';
        return () => cast.set(text);
      });
    }
  });

  group('increment() of such a column', () {
    late Application app;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .create();
      await app.boot();
      await DB.statement('CREATE TABLE accounts (id INTEGER, balance)');
    });

    tearDown(() => app.shutdown());

    /// What the model holds after [amount] is added to [balance].
    Future<Object?> sum(String balance, num amount) async {
      final account = _Account()..forceFill({'id': 1, 'balance': balance});
      await account.increment('balance', amount);
      return account.getAttr<Object?>('balance');
    }

    test('adds as whole numbers do', () async {
      final random = Random(1351);
      for (var i = 0; i < 2000; i++) {
        final balance = _rounded(_whole(_number(random)).$1, 4, 2);
        final num amount = switch (random.nextInt(3)) {
          0 => random.nextInt(1 << 32) - (1 << 31),
          1 => (random.nextInt(2000001) - 1000000) / 1000,
          _ => (random.nextInt(200001) - 100000) / 100,
        };
        final (a, aPlaces) = _whole(balance);
        final (b, bPlaces) = _whole('$amount');
        final ten = BigInt.from(10);
        final exact = a * ten.pow(6 - aPlaces) + b * ten.pow(6 - bPlaces);
        expect(
          await sum(balance, amount),
          _rounded(exact, 6, 2),
          reason: '$balance + $amount',
        );
      }
    });

    test('of a text that the cast does not take throws, and says so', () {
      final account = _Endless()..forceFill({'id': 1, 'balance': 1});
      return expectLater(
        account.increment('balance'),
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', 'balance')),
      );
    });

    test('takes one of any length', () async {
      final digits = '7' * 4999999;
      expect(await sum('${digits}7.5', 1), '${digits}8.50');
    });

    test('costs the length of the number', () async {
      await expectLinear(1 << 17, (n) {
        final balance = '${'9' * n}.99';
        return () => sum(balance, 0.01);
      });
    });
  });
}
