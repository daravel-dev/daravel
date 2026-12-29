import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';

/// Where a payment is. Only some moves are possible (see [canMoveTo]): a
/// late `pending` notification never takes a paid order back.
enum PaymentStatus {
  /// Created, waiting for payment.
  pending,

  /// Paid.
  paid,

  /// Refused or failed.
  failed,

  /// Expired unpaid.
  expired,

  /// Refunded.
  refunded;

  /// Whether a payment in this status may become [next]. A paid payment
  /// can only be refunded; failed and expired ones can still be paid
  /// (a gateway may settle after reporting a failure); refunded is final.
  bool canMoveTo(PaymentStatus next) => switch (this) {
    pending => next != pending,
    paid => next == refunded,
    failed || expired => next == paid,
    refunded => false,
  };

  /// The status named [value].
  static PaymentStatus parse(String value) =>
      values.firstWhere((s) => s.name == value);
}

/// A line of the order.
final class PaymentItem {
  /// A line of an order.
  const PaymentItem({
    required this.name,
    required this.price,
    this.quantity = 1,
    this.id,
  });

  /// Your item id.
  final String? id;

  /// The item's name.
  final String name;

  /// The unit price, in the currency's main unit (rupiah, dollars).
  final num price;

  /// How many.
  final int quantity;
}

/// Who pays.
final class PaymentCustomer {
  /// The customer's [name], [email] and [phone].
  const PaymentCustomer({this.name, this.email, this.phone});

  /// The customer's name.
  final String? name;

  /// The customer's email.
  final String? email;

  /// The customer's phone number.
  final String? phone;
}

/// What to charge.
final class PaymentRequest {
  /// A payment to create.
  const PaymentRequest({
    required this.orderId,
    required this.amount,
    this.currency = 'IDR',
    this.items = const [],
    this.customer,
    this.description,
    this.successUrl,
    this.cancelUrl,
    this.methods = const [],
    this.metadata = const {},
    this.idempotencyKey,
  });

  /// Your unique id of the order; the gateways key everything on it.
  final String orderId;

  /// The total, in the currency's main unit: `150000` rupiah, `19.99`
  /// dollars. Each gateway converts it as its API expects.
  final num amount;

  /// ISO 4217, upper case.
  final String currency;

  /// The order's lines.
  final List<PaymentItem> items;

  /// The customer.
  final PaymentCustomer? customer;

  /// What is paid for.
  final String? description;

  /// Where the customer returns after paying, or after giving up.
  final String? successUrl;

  /// Where the customer goes after cancelling.
  final String? cancelUrl;

  /// Payment methods to offer, in the gateway's names (`qris`,
  /// `bca_va`, `gopay` for Midtrans; `QRIS`, `BCA` for Xendit).
  final List<String> methods;

  /// Your own data stored with the payment.
  final Map<String, Object?> metadata;

  /// The same for every attempt that may make the same payment, for a
  /// gateway that then makes it once (Stripe's `Idempotency-Key`).
  /// `Payment.checkout` sets it, whatever is given here.
  final String? idempotencyKey;

  /// This request with [key] as its [idempotencyKey].
  PaymentRequest withIdempotencyKey(String key) => PaymentRequest(
    orderId: orderId,
    amount: amount,
    currency: currency,
    items: items,
    customer: customer,
    description: description,
    successUrl: successUrl,
    cancelUrl: cancelUrl,
    methods: methods,
    metadata: metadata,
    idempotencyKey: key,
  );
}

/// A payment started at a gateway: where to send the customer.
final class PaymentCheckout {
  /// Where to send the customer to pay.
  const PaymentCheckout({
    required this.gateway,
    required this.orderId,
    required this.reference,
    required this.redirectUrl,
    this.token,
    this.raw = const {},
  });

  /// The gateway.
  final String gateway;

  /// Your order id.
  final String orderId;

  /// The gateway's id of the payment (Snap token, invoice id, Checkout
  /// Session id).
  final String reference;

  /// The page the customer pays on.
  final String redirectUrl;

  /// A token for the gateway's own client widget (Midtrans Snap.js).
  final String? token;

  /// The gateway's raw answer.
  final Map<String, Object?> raw;

  /// The checkout as JSON.
  Map<String, Object?> toJson() => {
    'gateway': gateway,
    'order_id': orderId,
    'reference': reference,
    'redirect_url': redirectUrl,
    'token': ?token,
  };
}

/// What a gateway says about a payment, from a verified webhook or a
/// status query.
final class PaymentEvent {
  /// A gateway's notification about a payment.
  const PaymentEvent({
    required this.gateway,
    required this.eventId,
    required this.orderId,
    required this.status,
    required this.amount,
    this.currency,
    this.paymentType,
    this.reference,
    this.checkoutReference,
    this.occurredAt,
    this.raw = const {},
  });

  /// The gateway.
  final String gateway;

  /// Unique per notification: what the idempotency log keys on.
  final String eventId;

  /// Your order id.
  final String orderId;

  /// The status the gateway reports, or `null` for a notification that
  /// says nothing about it (an event this package does not follow).
  final PaymentStatus? status;

  /// The amount the gateway reports, in the main unit.
  final num? amount;

  /// The currency code.
  final String? currency;

  /// How it was paid.
  final String? paymentType;

  /// The gateway's reference.
  final String? reference;

  /// The [PaymentCheckout.reference] of the payment this is about, from a
  /// gateway that can have several payments for one order and names each the
  /// same way in both places: Stripe's session, Xendit's invoice. Then
  /// `PaymentManager.apply` tells the payment on record from another one of
  /// the order. Null, as Midtrans has it (its checkout gives a Snap token,
  /// its notification a transaction id): the order alone decides.
  final String? checkoutReference;

  /// When it happened.
  final DateTime? occurredAt;

  /// The notification as received.
  final Map<String, Object?> raw;
}

/// A webhook whose signature or token does not match: never from the
/// gateway, answered 401.
final class InvalidPaymentSignatureException extends HttpException {
  /// A webhook whose signature is wrong.
  const InvalidPaymentSignatureException([
    String message = 'Invalid payment notification signature.',
  ]) : super(401, message);
}

/// A gateway refused a request, or its answer cannot be used.
final class PaymentGatewayException extends DaravelException {
  /// The gateway refused a call: [status] and [body].
  const PaymentGatewayException(super.message, {this.status, this.body});

  /// The HTTP status of the answer. Null from [PaymentGateway.status] says that
  /// the gateway knows no such payment.
  final int? status;

  /// The response body.
  final String? body;
}

/// One payment gateway.
abstract interface class PaymentGateway {
  /// The name it is registered under (`midtrans`, `xendit`, `stripe`).
  String get name;

  /// Starts a payment and returns where the customer pays.
  Future<PaymentCheckout> create(PaymentRequest request);

  /// Asks the gateway where the payment is now (reconciliation).
  /// [reference] is the [PaymentCheckout.reference] when the gateway needs
  /// it rather than the order id. One that cannot do without says so with
  /// `ArgumentError.notNull('reference')`: a payment that has none is then
  /// left as it is.
  ///
  /// A [PaymentGatewayException] without a [PaymentGatewayException.status],
  /// or with 404, says that the gateway knows no such payment: one that is
  /// still `PaymentRecord.starting` is `failed` after a day and an hour of
  /// that. Any other error reaches who asked, so give an answer that cannot be
  /// read its status, and let the error of a connection through.
  Future<PaymentEvent> status(String orderId, {String? reference});

  /// Verifies a webhook ([InvalidPaymentSignatureException] when it is
  /// not from the gateway) and reads it.
  Future<PaymentEvent> parseWebhook(Request request);
}

/// A [PaymentGateway] that can find a payment it made by the order, for one
/// that would make a second payment when it is asked twice. Its events should
/// carry [PaymentEvent.checkoutReference].
abstract interface class PaymentLookup {
  /// The payment of [request]'s order that is paid, else one for [request]
  /// that can still be paid, else null. Asked before [PaymentGateway.create]
  /// when an earlier attempt has no known end.
  Future<PaymentFound?> findPayment(PaymentRequest request);
}

/// What a [PaymentLookup] found.
final class PaymentFound {
  /// A payment that the customer can still make, at [checkout].
  const PaymentFound.open(PaymentCheckout this.checkout) : paid = null;

  /// A payment that the customer has made: [paid] says so as a notification
  /// does, with its amount. `Payment.checkout` applies it and makes no other.
  const PaymentFound.paid(PaymentEvent this.paid) : checkout = null;

  /// Where the customer pays, of one that is open.
  final PaymentCheckout? checkout;

  /// The event that marks the order paid, of one that is.
  final PaymentEvent? paid;
}

/// Hex SHA-512 of [text].
String sha512Hex(String text) => sha512.convert(utf8.encode(text)).toString();

/// Hex HMAC-SHA256 of [message] with [key].
String hmacSha256Hex(String key, String message) =>
    Hmac(sha256, utf8.encode(key)).convert(utf8.encode(message)).toString();

/// Currencies without minor units, as Stripe takes them: their amounts
/// are sent as they are. Uganda's shilling (UGX) has none either, but Stripe
/// takes it in hundredths; so are all others, save the five with thousandths
/// (BHD, JOD, KWD, OMR and TND).
const Set<String> zeroDecimalCurrencies = {
  'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA', //
  'PYG', 'RWF', 'VND', 'VUV', 'XAF', 'XOF', 'XPF',
};

const Set<String> _threeDecimalCurrencies = {'BHD', 'JOD', 'KWD', 'OMR', 'TND'};

/// [amount] in the smallest unit of [currency], as Stripe takes it. Of three
/// decimals the last is 0: Stripe asks for that, and the order's column has
/// two.
int toMinorUnits(num amount, String currency) {
  final code = currency.toUpperCase();
  final whole = zeroDecimalCurrencies.contains(code);
  if (whole && amount is int) {
    return amount;
  }
  final hundredths = _hundredths(amount);
  if (whole) {
    // The column's two decimals first, then none: what is sent and what is
    // read back from the order are the same.
    final units = (hundredths.abs() + 50) ~/ 100;
    return hundredths.isNegative ? -units : units;
  }
  return _threeDecimalCurrencies.contains(code) ? hundredths * 10 : hundredths;
}

int _hundredths(num amount) {
  // Round the decimal sent to the order's DECIMAL(15,2) column. Scaling
  // the binary value first can turn 1.005 into 100.49999999999999.
  if (amount is double && amount.abs() >= 0.001 && amount.abs() < 1e13) {
    final parts = amount.abs().toString().split('.');
    final fraction = parts[1].padRight(3, '0');
    final thousandths = int.parse(parts[0] + fraction.substring(0, 3));
    final rounded = (thousandths + 5) ~/ 10;
    return amount.isNegative ? -rounded : rounded;
  }
  return (amount * 100).round();
}

/// [minor] back in the main unit of [currency].
num fromMinorUnits(int minor, String currency) {
  final code = currency.toUpperCase();
  return zeroDecimalCurrencies.contains(code)
      ? minor
      : minor / (_threeDecimalCurrencies.contains(code) ? 1000 : 100);
}
