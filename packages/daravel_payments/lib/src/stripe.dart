import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'secrets.dart';
import 'types.dart';
import 'webhook_checks.dart';

/// Stripe Checkout (hosted payment page) and its signed webhooks
/// (https://docs.stripe.com/webhooks#verify-manually): `Stripe-Signature`
/// carries `t=<timestamp>` and `v1=<HMAC-SHA256 of "t.body">` signatures.
final class StripeGateway implements PaymentGateway {
  /// Stripe Checkout, with the secret key from `STRIPE_SECRET`; an empty
  /// or blank key or webhook secret is an [ArgumentError].
  StripeGateway({
    required String secretKey,
    required String webhookSecret,
    this.name = 'stripe',
    this.tolerance = const Duration(minutes: 5),
    this.baseUrl = 'https://api.stripe.com',
  }) : secretKey = requireSecret(secretKey, 'secretKey'),
       webhookSecret = requireSecret(webhookSecret, 'webhookSecret');

  @override
  final String name;

  /// `sk_test_...` / `sk_live_...`.
  final String secretKey;

  /// The endpoint's signing secret (`whsec_...`).
  final String webhookSecret;

  /// How old a signed timestamp may be (replay protection; Stripe's
  /// libraries use five minutes).
  final Duration tolerance;

  /// The API's base URL.
  final String baseUrl;

  PendingRequest get _http => Http.withToken(secretKey).acceptJson().asForm();

  /// [amount] as Stripe takes it. Shillings of Uganda and krónur are sent in
  /// hundredths and have none: Stripe charges no fraction of them.
  static int _units(num amount, String currency) {
    final units = toMinorUnits(amount, currency);
    if (const {'ugx', 'isk'}.contains(currency) && units % 100 != 0) {
      throw ArgumentError.value(
        amount,
        'amount',
        'Stripe takes whole ${currency.toUpperCase()}',
      );
    }
    return units;
  }

  @override
  Future<PaymentCheckout> create(PaymentRequest request) async {
    final currency = request.currency.toLowerCase();
    final items = request.items.isNotEmpty
        ? request.items
        : [
            PaymentItem(
              name: request.description ?? request.orderId,
              price: request.amount,
            ),
          ];
    final prices = [for (final item in items) _units(item.price, currency)];
    // Stripe charges the sum of the lines, whatever the order's amount is.
    var sum = 0;
    for (final (i, item) in items.indexed) {
      sum += prices[i] * item.quantity;
    }
    if (sum != _units(request.amount, currency)) {
      throw ArgumentError.value(
        request.amount,
        'amount',
        'Stripe charges the sum of the items, '
            '${fromMinorUnits(sum, currency)}, not the amount',
      );
    }
    final form = <String, String>{
      'mode': 'payment',
      'client_reference_id': request.orderId,
      'metadata[order_id]': request.orderId,
      'payment_intent_data[metadata][order_id]': request.orderId,
      'success_url': ?request.successUrl,
      'cancel_url': ?request.cancelUrl,
      'customer_email': ?request.customer?.email,
      for (final (i, item) in items.indexed) ...{
        'line_items[$i][quantity]': '${item.quantity}',
        'line_items[$i][price_data][currency]': currency,
        'line_items[$i][price_data][unit_amount]': '${prices[i]}',
        'line_items[$i][price_data][product_data][name]': item.name,
      },
      for (final (i, method) in request.methods.indexed)
        'payment_method_types[$i]': method,
      for (final MapEntry(:key, :value) in request.metadata.entries)
        'metadata[$key]': '$value',
    };
    var http = _http;
    if (request.idempotencyKey case final key?) {
      // Stripe answers a repeated key with the session of the first request,
      // and refuses one that comes with other fields: those are another
      // session, so the fields are part of the key.
      final fields = hmacSha256Hex(key, jsonEncode(form)).substring(0, 32);
      http = http.withHeaders({'Idempotency-Key': '$key-$fields'});
    }
    final response = await http.post(
      '$baseUrl/v1/checkout/sessions',
      form: form,
    );
    if (!response.successful) {
      throw PaymentGatewayException(
        'Stripe refused the Checkout Session (${response.status}).',
        status: response.status,
        body: response.body,
      );
    }
    final body = jsonDecode(response.body) as Map<String, Object?>;
    return PaymentCheckout(
      gateway: name,
      orderId: request.orderId,
      reference: body['id']! as String,
      redirectUrl: body['url']! as String,
      raw: body,
    );
  }

  @override
  Future<PaymentEvent> status(String orderId, {String? reference}) async {
    if (reference == null) {
      throw ArgumentError.notNull('reference (the Checkout Session id)');
    }
    final response = await _http.get(
      '$baseUrl/v1/checkout/sessions/${Uri.encodeComponent(reference)}',
    );
    if (!response.successful) {
      throw PaymentGatewayException(
        'Stripe status failed (${response.status}).',
        status: response.status,
        body: response.body,
      );
    }
    final session = apiObject(response, 'Stripe status');
    final status = switch ((session['status'], session['payment_status'])) {
      _ when _isPaid(session) => PaymentStatus.paid,
      ('expired', _) => PaymentStatus.expired,
      _ => PaymentStatus.pending,
    };
    return _session(session, status, 'status:${session['id']}:${status.name}');
  }

  /// Whether [session] is paid. One that asked for no payment is, when it
  /// costs nothing: with an amount nobody has paid that.
  static bool _isPaid(Map<String, Object?> session) =>
      switch (session['payment_status']) {
        'paid' => true,
        'no_payment_required' => session['amount_total'] == 0,
        _ => false,
      };

  static const Set<String> _followed = {
    'checkout.session.completed',
    'checkout.session.async_payment_succeeded',
    'checkout.session.async_payment_failed',
    'checkout.session.expired',
  };

  @override
  Future<PaymentEvent> parseWebhook(Request request) async {
    // Decode the payload for signature verification, replacing malformed
    // UTF-8 with U+FFFD.
    final payload = utf8.decode(await request.bytes(), allowMalformed: true);
    verifySignature(
      payload,
      request.headers.first('stripe-signature') ?? '',
      now: Clock.now(),
    );
    final event = jsonDecode(payload) as Map<String, Object?>;
    final type = event['type'];
    if (!_followed.contains(type)) {
      // Whatever it holds is not about a payment of an order.
      return PaymentEvent(
        gateway: name,
        eventId: '${event['id']}',
        orderId: '',
        status: null,
        amount: null,
        raw: {'type': type},
      );
    }
    final data = event['data'] as Map<String, Object?>?;
    final object =
        (data?['object'] ?? const <String, Object?>{}) as Map<String, Object?>;
    final status = switch (type) {
      'checkout.session.completed' =>
        _isPaid(object) ? PaymentStatus.paid : PaymentStatus.pending,
      'checkout.session.async_payment_succeeded' => PaymentStatus.paid,
      'checkout.session.async_payment_failed' => PaymentStatus.failed,
      'checkout.session.expired' => PaymentStatus.expired,
      _ => null,
    };
    final created = event['created'];
    return requireAmountWhenPaid(
      _session(
        object,
        status,
        '${event['id']}',
        occurredAt: created is int
            ? DateTime.fromMillisecondsSinceEpoch(created * 1000, isUtc: true)
            : null,
      ),
    );
  }

  /// Throws [InvalidPaymentSignatureException] unless [header] holds a
  /// `v1` signature of `"<t>.<payload>"` by [webhookSecret] with a `t`
  /// within [tolerance] of [now]. Other schemes (`v0`) are ignored, as
  /// Stripe asks, against downgrades.
  void verifySignature(String payload, String header, {required DateTime now}) {
    int? timestamp;
    final signatures = <String>[];
    for (final part in header.split(',')) {
      final at = part.indexOf('=');
      if (at < 0) {
        continue;
      }
      final key = part.substring(0, at).trim();
      final value = part.substring(at + 1).trim();
      if (key == 't') {
        timestamp = int.tryParse(value);
      } else if (key == 'v1') {
        signatures.add(value);
      }
    }
    if (timestamp == null || signatures.isEmpty) {
      throw const InvalidPaymentSignatureException();
    }
    final expected = hmacSha256Hex(webhookSecret, '$timestamp.$payload');
    if (!signatures.any((s) => constantTimeEquals(s, expected))) {
      throw const InvalidPaymentSignatureException();
    }
    final age = now.millisecondsSinceEpoch ~/ 1000 - timestamp;
    if (age.abs() > tolerance.inSeconds) {
      throw const InvalidPaymentSignatureException(
        'Stripe signature timestamp outside the tolerance.',
      );
    }
  }

  PaymentEvent _session(
    Map<String, Object?> session,
    PaymentStatus? status,
    String eventId, {
    DateTime? occurredAt,
  }) {
    final currency = (session['currency'] as String?)?.toUpperCase();
    final total = session['amount_total'] as int?;
    final metadata = session['metadata'] as Map<String, Object?>?;
    return PaymentEvent(
      gateway: name,
      eventId: eventId,
      orderId:
          (session['client_reference_id'] ?? metadata?['order_id'] ?? '')
              as String,
      status: status,
      amount: total == null || currency == null
          ? null
          : fromMinorUnits(total, currency),
      currency: currency,
      // What the session takes; how it was paid only when that is one thing,
      // and when there was something to pay.
      paymentType: switch (session['payment_method_types']) {
        [final String only] when status == PaymentStatus.paid && total != 0 =>
          only,
        _ => null,
      },
      reference: session['id'] as String?,
      checkoutReference: session['id'] as String?,
      occurredAt: occurredAt,
      raw: session,
    );
  }
}
