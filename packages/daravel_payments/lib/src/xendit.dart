import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'amounts.dart';
import 'secrets.dart';
import 'types.dart';
import 'webhook_checks.dart';

/// Xendit invoices (payment links: virtual accounts, QRIS, e-wallets,
/// retail outlets, cards) and their callbacks, which carry the merchant's
/// verification token in `x-callback-token`.
///
/// This is Xendit's Invoice API (`POST /v2/invoices`), which Xendit
/// calls legacy next to its Payment Sessions; it remains the payment link
/// most Xendit merchants use.
final class XenditGateway implements PaymentGateway, PaymentLookup {
  /// Xendit invoices, with the secret key from `XENDIT_SECRET_KEY`; an
  /// empty or blank key or callback token is an [ArgumentError].
  XenditGateway({
    required String secretKey,
    required String callbackToken,
    this.name = 'xendit',
    this.baseUrl = 'https://api.xendit.co',
  }) : secretKey = requireSecret(secretKey, 'secretKey'),
       callbackToken = requireSecret(callbackToken, 'callbackToken');

  @override
  final String name;

  /// The secret API key (`xnd_development_...` in test mode).
  final String secretKey;

  /// The webhook verification token from the Dashboard's webhook
  /// settings.
  final String callbackToken;

  /// The API's base URL.
  final String baseUrl;

  PendingRequest get _http =>
      Http.withBasicAuth(secretKey, '').acceptJson().asJson();

  /// [amount] with the decimals the order's column has: 100000 * 1.11 is
  /// 111000.00000000001 as a double.
  static num _decimal(num amount, String currency, String what) {
    final units = exactMinorUnits(
      amount,
      currency,
      gateway: 'Xendit',
      what: what,
    );
    return amount is int ? amount : fromMinorUnits(units, currency);
  }

  @override
  Future<PaymentCheckout> create(PaymentRequest request) async {
    final customer = request.customer;
    final response = await _http.post(
      '$baseUrl/v2/invoices',
      json: {
        'external_id': request.orderId,
        'amount': _decimal(request.amount, request.currency, 'amount'),
        'currency': request.currency.toUpperCase(),
        'description': ?request.description,
        'payer_email': ?customer?.email,
        if (customer != null)
          'customer': {
            'given_names': ?customer.name,
            'email': ?customer.email,
            'mobile_number': ?customer.phone,
          },
        if (request.items.isNotEmpty)
          'items': [
            for (final item in request.items)
              {
                'name': item.name,
                'quantity': item.quantity,
                'price': _decimal(item.price, request.currency, priceOf(item)),
              },
          ],
        if (request.methods.isNotEmpty) 'payment_methods': request.methods,
        'success_redirect_url': ?request.successUrl,
        'failure_redirect_url': ?request.cancelUrl,
        if (request.metadata.isNotEmpty) 'metadata': request.metadata,
      },
    );
    if (!response.successful) {
      throw PaymentGatewayException(
        'Xendit refused the invoice (${response.status}).',
        status: response.status,
        body: response.body,
      );
    }
    final body = jsonDecode(response.body) as Map<String, Object?>;
    return PaymentCheckout(
      gateway: name,
      orderId: request.orderId,
      reference: body['id']! as String,
      redirectUrl: body['invoice_url']! as String,
      raw: body,
    );
  }

  /// Xendit makes an invoice for every request, also for an external id it
  /// has one for. One that is paid counts whatever its amount: the amount is
  /// compared when it is applied. A refund leaves an invoice paid.
  @override
  Future<PaymentFound?> findPayment(PaymentRequest request) async {
    final response = await _http.get(
      '$baseUrl/v2/invoices',
      query: {'external_id': request.orderId},
    );
    if (!response.successful) {
      throw PaymentGatewayException(
        'Xendit did not say whether it has the invoice (${response.status}).',
        status: response.status,
        body: response.body,
      );
    }
    final currency = request.currency.toUpperCase();
    final invoices = [
      for (final invoice in jsonDecode(response.body) as List<Object?>)
        if (invoice case final Map<String, Object?> own
            when own['external_id'] == request.orderId)
          own,
    ];
    for (final invoice in invoices) {
      if (mapStatus('${invoice['status']}') == PaymentStatus.paid) {
        return PaymentFound.paid(_event(invoice, prefix: 'status:'));
      }
    }
    for (final invoice in invoices) {
      if (invoice
          case {
            'id': final String id,
            'invoice_url': final String url,
            'status': 'PENDING',
            'amount': final num amount,
          }
          when (invoice['currency'] ?? currency) == currency &&
              toMinorUnits(amount, currency) ==
                  toMinorUnits(request.amount, currency)) {
        return PaymentFound.open(
          PaymentCheckout(
            gateway: name,
            orderId: request.orderId,
            reference: id,
            redirectUrl: url,
            raw: invoice,
          ),
        );
      }
    }
    return null;
  }

  @override
  Future<PaymentEvent> status(String orderId, {String? reference}) async {
    final response = reference != null
        ? await _http.get(
            '$baseUrl/v2/invoices/${Uri.encodeComponent(reference)}',
          )
        : await _http.get(
            '$baseUrl/v2/invoices',
            query: {'external_id': orderId},
          );
    if (!response.successful) {
      throw PaymentGatewayException(
        'Xendit status failed (${response.status}).',
        status: response.status,
        body: response.body,
      );
    }
    Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      decoded = null;
    }
    if (decoded is List && decoded.isEmpty) {
      throw PaymentGatewayException('Xendit has no invoice for $orderId.');
    }
    // The newest invoice for the order, when a list.
    final invoice = decoded is List ? decoded.first : decoded;
    if (invoice is! Map<String, Object?>) {
      throw PaymentGatewayException(
        'Xendit status answered ${response.status} without an invoice.',
        status: response.status,
        body: response.body,
      );
    }
    return _event(invoice, prefix: 'status:');
  }

  @override
  Future<PaymentEvent> parseWebhook(Request request) async {
    final token = request.headers.first('x-callback-token');
    if (token == null || !constantTimeEquals(token, callbackToken)) {
      throw const InvalidPaymentSignatureException();
    }
    final Object? body;
    try {
      body = decodeUntrustedJson(await request.bytes());
    } on FormatException {
      throw const BadRequestHttpException('Not a Xendit callback.');
    }
    if (body is! Map<String, Object?> || body['external_id'] == null) {
      throw const BadRequestHttpException('Not a Xendit invoice callback.');
    }
    return requireAmountWhenPaid(_event(body));
  }

  PaymentEvent _event(Map<String, Object?> invoice, {String prefix = ''}) {
    final status = '${invoice['status']}';
    final paidAt = invoice['paid_at'] as String?;
    return PaymentEvent(
      gateway: name,
      eventId: '$prefix${invoice['id']}:$status',
      orderId: '${invoice['external_id']}',
      status: mapStatus(status),
      amount: (invoice['paid_amount'] ?? invoice['amount']) as num?,
      currency: invoice['currency'] as String?,
      paymentType:
          (invoice['payment_channel'] ?? invoice['payment_method']) as String?,
      reference: invoice['id'] as String?,
      checkoutReference: invoice['id'] as String?,
      occurredAt: paidAt == null ? null : DateTime.tryParse(paidAt),
      raw: invoice,
    );
  }

  /// An invoice's `status` as a [PaymentStatus]: `PAID` and `SETTLED`
  /// are paid.
  static PaymentStatus? mapStatus(String status) => switch (status) {
    'PAID' || 'SETTLED' => PaymentStatus.paid,
    'PENDING' => PaymentStatus.pending,
    'EXPIRED' => PaymentStatus.expired,
    _ => null,
  };
}
