import 'types.dart';

/// [amount] as [toMinorUnits] has it, for a request to [gateway]. One that
/// [currency] cannot hold is an [ArgumentError] that names [what], and not
/// rounded: the customer would pay something else than the order says. With
/// [whole] the gateway takes no fraction, whatever the currency has.
int exactMinorUnits(
  num amount,
  String currency, {
  required String gateway,
  required String what,
  bool whole = false,
}) {
  final code = currency.toUpperCase();
  if (amount.isFinite) {
    final units = toMinorUnits(amount, code);
    final held = fromMinorUnits(units, code);
    // What doubles leave behind is no fraction: 100000 * 1.11 is
    // 111000.00000000001, and 100000000.10 - 100000000 is 0.09999999403953552.
    // A millionth, and two units in the last place of the amount.
    if ((amount - held).abs() <= 0.000001 + amount.abs() * 4.5e-16 &&
        (!whole || held % 1 == 0)) {
      return units;
    }
  }
  throw ArgumentError.value(
    amount,
    what,
    whole || zeroDecimalCurrencies.contains(code)
        ? '$gateway takes whole $code'
        : '$gateway takes $code with two decimals',
  );
}

/// How an error of [exactMinorUnits] names the price of [item].
String priceOf(PaymentItem item) => 'price of "${item.name}"';
