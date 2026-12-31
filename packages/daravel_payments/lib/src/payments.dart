import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'fake.dart';
import 'midtrans.dart';
import 'stripe.dart';
import 'types.dart';
import 'xendit.dart';

/// The `PAYMENT_*`, `MIDTRANS_*`, `XENDIT_*` and `STRIPE_*` settings (the
/// names of the gateways' Laravel packages: midtrans-php's
/// `MIDTRANS_IS_PRODUCTION`, Cashier's `STRIPE_SECRET`).
final class PaymentsConfig implements ConfigSection {
  /// Payment settings; usually from `.env` ([PaymentsConfig.fromEnv]).
  const PaymentsConfig({
    this.defaultGateway = 'midtrans',
    this.midtransServerKey,
    this.midtransProduction = false,
    this.xenditSecretKey,
    this.xenditWebhookToken,
    this.stripeSecret,
    this.stripeWebhookSecret,
  });

  /// The settings in `PAYMENT_*`, `MIDTRANS_*`, `XENDIT_*` and `STRIPE_*`.
  factory PaymentsConfig.fromEnv(Env env) {
    // An empty or blank key is no key.
    String? read(String key) {
      final value = env.maybeString(key);
      return value == null || value.trim().isEmpty ? null : value;
    }

    return PaymentsConfig(
      defaultGateway: env.string('PAYMENT_GATEWAY', 'midtrans'),
      midtransServerKey: read('MIDTRANS_SERVER_KEY'),
      midtransProduction: env.boolean('MIDTRANS_IS_PRODUCTION', false),
      xenditSecretKey: read('XENDIT_SECRET_KEY'),
      xenditWebhookToken: read('XENDIT_WEBHOOK_TOKEN'),
      stripeSecret: read('STRIPE_SECRET'),
      stripeWebhookSecret: read('STRIPE_WEBHOOK_SECRET'),
    );
  }

  /// The gateway used when none is named.
  final String defaultGateway;

  /// The Midtrans server key.
  final String? midtransServerKey;

  /// Whether Midtrans runs in production rather than the sandbox.
  final bool midtransProduction;

  /// The Xendit secret key.
  final String? xenditSecretKey;

  /// The token Xendit sends with webhooks.
  final String? xenditWebhookToken;

  /// The Stripe secret key.
  final String? stripeSecret;

  /// The secret verifying Stripe webhooks.
  final String? stripeWebhookSecret;

  @override
  String get key => 'payments';

  /// Never the keys themselves.
  @override
  Map<String, Object?> toMap() => {
    'default': defaultGateway,
    'midtrans': midtransServerKey != null,
    'midtrans_production': midtransProduction,
    'xendit': xenditSecretKey != null && xenditWebhookToken != null,
    'stripe': stripeSecret != null && stripeWebhookSecret != null,
  };
}

/// A row of `payment_transactions`.
final class PaymentRecord {
  /// A stored payment.
  const PaymentRecord({
    required this.id,
    required this.orderId,
    required this.gateway,
    required this.amount,
    required this.currency,
    required this.status,
    this.reference,
    this.paymentType,
    this.paidAt,
    this.metadata = const {},
    this.starting = false,
  });

  /// The payment in a row of the transactions table.
  factory PaymentRecord.fromRow(Map<String, Object?> row) {
    final metadata = _metadataOf(row);
    final started = metadata.remove(_Attempt.field) != null;
    final status = PaymentStatus.parse(row['status']! as String);
    final paidAt = row['paid_at'];
    return PaymentRecord(
      id: row['id']!,
      orderId: row['order_id']! as String,
      gateway: row['gateway']! as String,
      reference: row['gateway_reference'] as String?,
      amount: num.parse('${row['amount']}'),
      currency: row['currency']! as String,
      status: status,
      paymentType: row['payment_type'] as String?,
      // Text without a zone (MySQL's `Y-m-d H:i:s`) is UTC, as written.
      paidAt: paidAt is DateTime ? paidAt.toUtc() : parseDateTime(paidAt),
      metadata: metadata,
      starting:
          started &&
          status == PaymentStatus.pending &&
          row['gateway_reference'] == null,
    );
  }

  static Map<String, Object?> _metadataOf(Map<String, Object?> row) =>
      switch (row['metadata']) {
        final String text when text.isNotEmpty =>
          jsonDecode(text) as Map<String, Object?>,
        _ => {},
      };

  /// The row id.
  final Object id;

  /// Your order id.
  final String orderId;

  /// The gateway that handles it.
  final String gateway;

  /// The gateway's own reference.
  final String? reference;

  /// The amount.
  final num amount;

  /// The currency code (`IDR`).
  final String currency;

  /// Where the payment stands.
  final PaymentStatus status;

  /// How it was paid (`bank_transfer`, `card`...), once known.
  final String? paymentType;

  /// When it was paid.
  final DateTime? paidAt;

  /// Your own data stored with it.
  final Map<String, Object?> metadata;

  /// Whether the gateway was, or is being, asked for this `pending` payment
  /// and its answer is not recorded: it may have the payment or not.
  final bool starting;

  /// Never answered, as far as is known: [starting], or given up since.
  bool get _noAnswer =>
      starting || status == PaymentStatus.failed && reference == null;

  /// The payment as JSON.
  Map<String, Object?> toJson() => {
    'order_id': orderId,
    'gateway': gateway,
    'reference': reference,
    'amount': amount,
    'currency': currency,
    'status': status.name,
    'payment_type': paymentType,
    'paid_at': paidAt?.toUtc().toIso8601String(),
  };
}

/// One attempt to start a payment, kept in the row's `metadata` beside the
/// application's own: an existing table needs no new column for it.
final class _Attempt {
  _Attempt(this.key, this.at, {required this.turn, this.until, this.checkout});

  /// A first attempt, or one the gateway must not take for an earlier one.
  factory _Attempt.fresh() {
    final now = Clock.now().toUtc();
    return _Attempt(Str.uuid(), now, turn: Str.uuid(), until: now.add(ask));
  }

  /// The attempt of [row], when it has one.
  static _Attempt? of(Map<String, Object?> row) {
    final json = PaymentRecord._metadataOf(row)[field];
    if (json is! Map<String, Object?>) {
      return null;
    }
    final reference = row['gateway_reference'];
    final url = json['url'];
    return _Attempt(
      json['key']! as String,
      DateTime.parse(json['at']! as String),
      turn: json['turn'] as String?,
      until: DateTime.tryParse('${json['until']}'),
      checkout: reference is String && url is String
          ? PaymentCheckout(
              gateway: row['gateway']! as String,
              orderId: row['order_id']! as String,
              reference: reference,
              redirectUrl: url,
              token: json['token'] as String?,
            )
          : null,
    );
  }

  static const String field = '_checkout';

  /// How long a payment page is good for: Stripe's and Midtrans' last a day,
  /// and Stripe knows an `Idempotency-Key` for as long.
  static const Duration life = Duration(hours: 24);

  /// How long one call may ask the gateway before another takes its turn:
  /// longer than a request of `Http` takes (30 seconds). A call that asks
  /// twice takes a turn for each.
  static const Duration ask = Duration(seconds: 40);

  /// The reference made here, before the gateway has given its own.
  final String key;

  /// When [key] was made.
  final DateTime at;

  /// Which call of `checkout` asks the gateway: one at a time, since two
  /// answers can be two payments.
  final String? turn;

  /// Until when that call may be asking; null once it has ended.
  final DateTime? until;

  /// What the gateway answered.
  final PaymentCheckout? checkout;

  bool get isOver => Clock.now().difference(at) >= life;

  /// How long the call that asks may still take.
  Duration get left => until?.difference(Clock.now()) ?? Duration.zero;

  /// The same key, asked again by another call.
  _Attempt next() =>
      _Attempt(key, at, turn: Str.uuid(), until: Clock.now().toUtc().add(ask));

  /// Without an answer, and nobody asking.
  _Attempt ended() => _Attempt(key, at, turn: turn);

  String metadata(Map<String, Object?> own, [PaymentCheckout? checkout]) =>
      jsonEncode({
        ...own,
        field: {
          'key': key,
          'at': at.toIso8601String(),
          'turn': ?turn,
          if (checkout == null) 'until': ?until?.toIso8601String(),
          'url': ?checkout?.redirectUrl,
          'token': ?checkout?.token,
        },
      });
}

/// Dispatched after the commit that marked a payment paid.
final class PaymentPaid {
  /// Dispatched when [payment] is paid, from [event].
  const PaymentPaid(this.payment, this.event);

  /// The payment.
  final PaymentRecord payment;

  /// The gateway's notification.
  final PaymentEvent event;
}

/// Money came in twice for one order: [event] says that another payment than
/// the one on record is paid, and the order was paid already. The record stays
/// as it was. Somebody has to give one of the two back. It can come more than
/// once for one second payment: a listener that refunds does so once for each
/// [PaymentEvent.checkoutReference].
final class PaymentPaidTwice {
  /// Dispatched when a second payment of the order of [payment] is paid.
  const PaymentPaidTwice(this.payment, this.event);

  /// The payment on record.
  final PaymentRecord payment;

  /// The gateway's notification of the other one, which
  /// [PaymentEvent.checkoutReference] names.
  final PaymentEvent event;
}

/// Dispatched after the commit that marked a payment failed.
final class PaymentFailed {
  /// Dispatched when [payment] failed.
  const PaymentFailed(this.payment, this.event);

  /// The payment.
  final PaymentRecord payment;

  /// The gateway's notification.
  final PaymentEvent event;
}

/// Dispatched after the commit that marked a payment expired.
final class PaymentExpired {
  /// Dispatched when [payment] expired unpaid.
  const PaymentExpired(this.payment, this.event);

  /// The payment.
  final PaymentRecord payment;

  /// The gateway's notification.
  final PaymentEvent event;
}

/// Dispatched after the commit that marked a payment refunded.
final class PaymentRefunded {
  /// Dispatched when [payment] was refunded.
  const PaymentRefunded(this.payment, this.event);

  /// The payment.
  final PaymentRecord payment;

  /// The gateway's notification.
  final PaymentEvent event;
}

/// A verified notification whose currency or amount is not the order's:
/// nothing was changed. An error in the log says so too. Worth an alert.
final class PaymentAmountMismatch {
  /// Dispatched when a notification's currency or amount differs from
  /// [payment]'s; the payment is left as it was.
  const PaymentAmountMismatch(this.payment, this.event);

  /// The payment.
  final PaymentRecord payment;

  /// The gateway's notification.
  final PaymentEvent event;
}

/// What [PaymentManager.apply] did with an event.
enum PaymentOutcome {
  /// The payment moved to the event's status.
  applied,

  /// This event moved the payment before (the idempotency log has it
  /// as handled).
  duplicate,

  /// The payment is in that status already, or another payment of the order
  /// was paid as well ([PaymentPaidTwice]).
  unchanged,

  /// A move that cannot happen (a late `pending` after `paid`), an event
  /// that says nothing about the status, or one that another payment of the
  /// order than the one on record is no longer to be paid.
  ignored,

  /// No payment with that order id and gateway.
  unknownOrder,

  /// The amount or currency is not the order's; nothing changed.
  amountMismatch,
}

/// Another call has started the payment of the order meanwhile.
final class _Superseded extends DaravelException {
  _Superseded(String orderId, String reference)
    : super(
        'Order $orderId has another payment on record; the one just made '
        '($reference) is not used.',
      );

  /// Or may have: the record cannot be read.
  _Superseded.perhaps(String orderId, String reference)
    : super(
        'The gateway answered late for order $orderId, and the answer could '
        'not be recorded: another call may have started the payment by now, '
        'so the one just made ($reference) is not used.',
      );
}

/// The gateway has a payment of the order that is paid, and the record does
/// not take it.
final class _NotApplied extends DaravelException {
  _NotApplied(
    String orderId,
    String gateway,
    PaymentEvent paid,
    PaymentOutcome outcome,
  ) : super(
        'Order $orderId has a payment at $gateway that is paid '
        '(${paid.checkoutReference ?? paid.reference}) and could not be '
        'applied: ${outcome.name}. No other was made.',
      );
}

/// The database takes the order's id for that of [other].
final class _TakenFor extends DaravelException {
  _TakenFor(String orderId, String other, String gateway)
    : super(
        'Order [$orderId] cannot be paid at $gateway: the database takes its '
        'id for that of order [$other], which has a payment there. Order ids '
        'have to differ in more than letter case, accents or spaces at the '
        'end. The gateway was not asked.',
      );
}

/// Gateways, the transactions table and the webhook logic.
final class PaymentManager {
  /// A manager of [config]'s gateways, or of the gateways given.
  PaymentManager(this.config, {Map<String, PaymentGateway>? gateways})
    : _gateways = {...?gateways};

  /// The table of payments.
  static const String transactionsTable = 'payment_transactions';

  /// The table of received webhooks.
  static const String webhookLogTable = 'payment_webhook_logs';

  /// The payment settings.
  final PaymentsConfig config;
  final Map<String, PaymentGateway> _gateways;
  FakePaymentGateway? _fake;

  /// The fake installed by `Payment.fake()`, if any.
  FakePaymentGateway? get fake => _fake;

  /// Adds (or replaces) a gateway, e.g. a second Midtrans account.
  void register(PaymentGateway gateway) => _gateways[gateway.name] = gateway;

  /// The gateway [name] (the default one when null), built from the
  /// settings the first time.
  PaymentGateway gateway([String? name]) {
    final key = name ?? config.defaultGateway;
    final fake = _fake;
    if (fake != null) {
      return fake.named(key);
    }
    return _gateways[key] ??= _build(key);
  }

  PaymentGateway _build(String name) {
    final c = config;
    switch (name) {
      case 'midtrans' when c.midtransServerKey != null:
        return MidtransGateway(
          serverKey: c.midtransServerKey!,
          production: c.midtransProduction,
        );
      case 'xendit'
          when c.xenditSecretKey != null && c.xenditWebhookToken != null:
        return XenditGateway(
          secretKey: c.xenditSecretKey!,
          callbackToken: c.xenditWebhookToken!,
        );
      case 'stripe'
          when c.stripeSecret != null && c.stripeWebhookSecret != null:
        return StripeGateway(
          secretKey: c.stripeSecret!,
          webhookSecret: c.stripeWebhookSecret!,
        );
      case 'midtrans' || 'xendit' || 'stripe':
        throw ConfigException(
          'The $name gateway needs ${_missingKeys(name).join(' and ')} in .env.',
        );
      default:
        throw NotFoundHttpException('No payment gateway [$name].');
    }
  }

  /// The settings of the gateway [name] that have no value.
  List<String> _missingKeys(String name) => [
    for (final (setting, value) in switch (name) {
      'midtrans' => [('MIDTRANS_SERVER_KEY', config.midtransServerKey)],
      'xendit' => [
        ('XENDIT_SECRET_KEY', config.xenditSecretKey),
        ('XENDIT_WEBHOOK_TOKEN', config.xenditWebhookToken),
      ],
      _ => [
        ('STRIPE_SECRET', config.stripeSecret),
        ('STRIPE_WEBHOOK_SECRET', config.stripeWebhookSecret),
      ],
    })
      if (value == null) setting,
  ];

  /// Replaces every gateway with a [FakePaymentGateway].
  FakePaymentGateway installFake() => _fake = FakePaymentGateway();

  /// Undoes the fake.
  void removeFake() => _fake = null;

  /// Starts a payment at [gateway] and records it as `pending`: once before
  /// the gateway is asked ([PaymentRecord.starting]), so that its
  /// notification finds the order whatever happens to this process, and
  /// again with its answer. An order id longer than 255 Unicode characters
  /// throws [ArgumentError] before the gateway is called or the database is
  /// touched.
  ///
  /// The same order again, with the same amount: when the first call has its
  /// answer, the same checkout for a day (without [PaymentCheckout.raw]),
  /// also when the items, methods or URLs are others, since two pages can be
  /// paid twice; while it still asks, this one waits for its answer, up to
  /// 40 seconds, and as long again when that call first looks for an earlier
  /// payment ([PaymentLookup]); when it has none (the gateway did not
  /// answer, the process ended), the gateway is asked again in a way that
  /// makes no second payment where it can tell. An order that is paid, has ended, or has a
  /// payment of another amount throws [UniqueConstraintViolationException]
  /// before the gateway is asked, and so does one that the lookup finds to be
  /// paid, once that is recorded. When the gateway refuses the payment (a
  /// 4xx other than 408, 409 and 425) no record is left, unless an earlier
  /// attempt had no answer. A call whose request takes longer than 40 seconds can
  /// be overtaken by another: it gives the other's checkout, or throws a
  /// [DaravelException] with the reference it does not use when there is
  /// none of its amount, or when the database fails and cannot tell.
  ///
  /// An order whose id the database takes for that of another order (MySQL's
  /// default collation, for `abc` and `ABC`) throws a [DaravelException]
  /// before the gateway is asked.
  ///
  /// A [CancellationToken] cancelled before stops it; one cancelled while
  /// the gateway is asked does not, so that the payment is recorded.
  ///
  /// Inside a [DB.transaction] of the application, on any connection, it
  /// throws a [StateError] and asks nobody: a payment does not roll back, and
  /// its record or its order would. So does work that goes on after such a
  /// transaction ended without a commit. Call it after that transaction, or in
  /// [DB.afterCommit].
  Future<PaymentCheckout> checkout(
    PaymentRequest request, {
    String? gateway,
  }) async {
    if (request.orderId.runes.take(256).length > 255) {
      throw ArgumentError.value(
        request.orderId.runes.length,
        'orderId',
        'An order id holds at most 255 Unicode characters',
      );
    }
    final caller = CancellationToken.current;
    caller?.throwIfCancelled();
    // ignore: invalid_use_of_internal_member (asked for payments)
    if (DB.manager.inAnyApplicationTransaction) {
      throw StateError(
        'Payment.checkout cannot run inside DB.transaction, nor in work that '
        'goes on after one that did not commit: a rollback takes the order or '
        'the record of the payment, and the customer could still pay. Call it after the transaction has returned, or in '
        'DB.afterCommit(...). The gateway was not asked.',
      );
    }
    final target = this.gateway(gateway);
    var (attempt, :again) = await _start(request, target.name);
    if (attempt.checkout case final checkout?) {
      return checkout;
    }
    final cancelled = caller?.isCancelled ?? false;
    // Not cancelled from here: once the request is sent the payment may be
    // made, whether its answer is read or not.
    return CancellationToken.uncancellable(() async {
      if (cancelled) {
        // Nobody waits for a gateway that is not asked.
        await _notStarted(request, target.name, attempt, null, again: again);
        caller!.throwIfCancelled();
      }
      // Nothing was made here, so a cancel counts again.
      Future<PaymentCheckout> anew() {
        Future<PaymentCheckout> checkout() =>
            this.checkout(request, gateway: gateway);
        return caller == null ? checkout() : caller.run(checkout);
      }

      final PaymentCheckout checkout;
      try {
        PaymentCheckout? known;
        if (again && target is PaymentLookup) {
          final found = await (target as PaymentLookup).findPayment(request);
          if (found?.paid case final paid?) {
            await _applyPaid(request.orderId, target.name, paid);
            // Refused, as any order that is paid.
            return await anew();
          }
          known = found?.checkout;
          if (known == null) {
            final next = await _anotherTurn(request, target.name, attempt);
            if (next == null) {
              // Another call has the turn, or a notification came.
              return await anew();
            }
            attempt = next;
          }
        }
        checkout =
            known ??
            await target.create(request.withIdempotencyKey(attempt.key));
      } on Object catch (error) {
        await _notStarted(request, target.name, attempt, error, again: again);
        rethrow;
      }
      try {
        return await _record(request, checkout, target.name, attempt) ??
            checkout;
      } on _Superseded {
        rethrow;
      } on Object catch (error, stackTrace) {
        // The customer can pay: the record from before finds the order.
        Container.currentOrNull?.tryMake<Logger>()?.error(
          'Payment started, but the answer of the gateway is not recorded',
          error: error,
          stackTrace: stackTrace,
          context: _context(request, checkout, target.name),
        );
        if (attempt.left <= Duration.zero) {
          // Another call can have the turn, and its page be out already.
          throw _Superseded.perhaps(request.orderId, checkout.reference);
        }
        return checkout;
      }
    });
  }

  /// Applies [paid], which the gateway tells of a payment that this
  /// application had no answer about, and throws unless the order is paid
  /// then: a second payment must not be made beside it either way.
  Future<void> _applyPaid(
    String orderId,
    String gateway,
    PaymentEvent paid,
  ) async {
    final outcome = await _apply(paid);
    final payment = await find(orderId, gateway: gateway);
    if (payment?.status != PaymentStatus.paid &&
        payment?.status != PaymentStatus.refunded) {
      throw _NotApplied(orderId, gateway, paid, outcome);
    }
  }

  /// The row of the order at [gateway], locked with [lock]. A database can
  /// compare more loosely than the gateway: MySQL's default collation finds
  /// `ABC` for `abc`, and without the spaces at its end. Such a row is that
  /// of [other].
  static Future<({Map<String, Object?>? row, Map<String, Object?>? other})>
  _look(String gateway, String orderId, {bool lock = false}) async {
    var query = DB
        .table(transactionsTable)
        .where('gateway', gateway)
        .where('order_id', orderId);
    if (lock) {
      query = query.lockForUpdate();
    }
    final row = await query.first();
    return row == null || row['order_id'] == orderId
        ? (row: row, other: null)
        : (row: null, other: row);
  }

  /// [_look] for a payment to be started: the row of another order stands in
  /// its way, as the unique index takes the two ids for one.
  static Future<Map<String, Object?>?> _row(
    String gateway,
    String orderId, {
    bool lock = false,
  }) async {
    final (:row, :other) = await _look(gateway, orderId, lock: lock);
    if (other != null) {
      throw _TakenFor(orderId, '${other['order_id']}', gateway);
    }
    return row;
  }

  static Map<String, Object?> _context(
    PaymentRequest request,
    PaymentCheckout checkout,
    String gateway,
  ) => {
    'gateway': gateway,
    'order_id': request.orderId,
    'reference': checkout.reference,
  };

  /// Records that [gateway] is about to be asked, by this call alone. When
  /// the order has a row, answers the attempt it holds
  /// ([_Attempt.checkout] when that has an answer), waits while another call
  /// asks, or goes on with the attempt when that one has ended.
  Future<(_Attempt, {bool again})> _start(
    PaymentRequest request,
    String gateway,
  ) async {
    (UniqueConstraintViolationException, StackTrace)? taken;
    String? waitedFor;
    var unseen = 0;
    while (true) {
      if (taken == null) {
        try {
          final first = _Attempt.fresh();
          // A savepoint in a refreshDatabase test, which goes on when the row
          // is there.
          await DB.transaction(() => _insert(request, null, gateway, first));
          return (first, again: false);
        } on UniqueConstraintViolationException catch (error, stackTrace) {
          taken = (error, stackTrace);
        }
      }
      final (error, stackTrace) = taken;
      Never refuse() => Error.throwWithStackTrace(error, stackTrace);

      final (row, attempt) = await DB.transaction(
        () => _takeOver(request, gateway, waitedFor: waitedFor),
      );
      if (attempt != null) {
        return (attempt, again: true);
      }
      if (row == null) {
        // The gateway refused the payment meanwhile, and this one starts
        // anew. Or the duplicate is of another unique index.
        if (++unseen > 3) {
          refuse();
        }
        taken = null;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        CancellationToken.current?.throwIfCancelled();
        continue;
      }
      unseen = 0;
      final held = _Attempt.of(row);
      if (held == null || held.checkout != null || !_unanswered(row)) {
        refuse();
      }
      waitedFor = await _ended(request, gateway, held) ? null : held.turn;
    }
  }

  /// Waits until the call that has the turn of [held] has ended, or another
  /// has the turn; false when its time runs out first, by the clock of this
  /// process also when that of the other is ahead.
  Future<bool> _ended(
    PaymentRequest request,
    String gateway,
    _Attempt held,
  ) async {
    final limit = held.left < _Attempt.ask ? held.left : _Attempt.ask;
    final waited = Stopwatch()..start();
    while (waited.elapsed < limit) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      CancellationToken.current?.throwIfCancelled();
      final row = await _row(gateway, request.orderId);
      final now = row == null ? null : _Attempt.of(row);
      if (row == null ||
          now == null ||
          now.turn != held.turn ||
          now.until == null ||
          !_unanswered(row)) {
        return true;
      }
    }
    return false;
  }

  static bool _sameAmount(PaymentRecord payment, PaymentRequest request) =>
      payment.currency == request.currency.toUpperCase() &&
      toMinorUnits(payment.amount, payment.currency) ==
          toMinorUnits(request.amount, payment.currency);

  /// Whether the payment of [row] can be tried again when it has no answer:
  /// also when payment:check has given it up, but not once a notification
  /// ended it.
  static bool _unanswered(Map<String, Object?> row) {
    final payment = PaymentRecord.fromRow(row);
    return payment.status == PaymentStatus.pending ||
        payment.status == PaymentStatus.failed && payment.reference == null;
  }

  /// The row of the order, and the attempt this call goes on with: null when
  /// it can not, or not yet. The turn of [waitedFor] has run out.
  Future<(Map<String, Object?>?, _Attempt?)> _takeOver(
    PaymentRequest request,
    String gateway, {
    String? waitedFor,
  }) async {
    final row = await _row(gateway, request.orderId, lock: true);
    final held = row == null ? null : _Attempt.of(row);
    if (row == null || held == null) {
      return (row, null);
    }
    final payment = PaymentRecord.fromRow(row);
    final same = _sameAmount(payment, request);
    if (held.checkout != null) {
      final usable =
          same && payment.status == PaymentStatus.pending && !held.isOver;
      return (row, usable ? held : null);
    }
    if (!_unanswered(row) ||
        held.left > Duration.zero && held.turn != waitedFor) {
      return (row, null);
    }
    final next = same && !held.isOver ? held.next() : _Attempt.fresh();
    await DB.table(transactionsTable).where('id', payment.id).update({
      'amount': request.amount,
      'currency': request.currency.toUpperCase(),
      'status': PaymentStatus.pending.name,
      'metadata': next.metadata(request.metadata),
      'updated_at': Clock.now().toUtc(),
    });
    return (row, next);
  }

  /// A new turn for the call that has that of [attempt], so that its next
  /// question has the whole time; null when it has lost the turn, or there is
  /// nothing left to ask for.
  Future<_Attempt?> _anotherTurn(
    PaymentRequest request,
    String gateway,
    _Attempt attempt,
  ) => DB.transaction(() async {
    final row = await _row(gateway, request.orderId, lock: true);
    if (row == null ||
        _Attempt.of(row)?.turn != attempt.turn ||
        !_unanswered(row)) {
      return null;
    }
    final next = attempt.next();
    await DB.table(transactionsTable).where('id', row['id']).update({
      'metadata': next.metadata(request.metadata),
    });
    return next;
  });

  /// After [PaymentGateway.create] threw [error], or a cancel came before the
  /// gateway was asked (null). A gateway that refused a first attempt, or was
  /// not asked, has no payment: the row goes, and the order can be sent
  /// again. One that
  /// answered otherwise is asked with a new key next time, since Stripe
  /// repeats an error too for a key it knows. Without an answer the payment
  /// may be there: the row and its key stay.
  Future<void> _notStarted(
    PaymentRequest request,
    String gateway,
    _Attempt attempt,
    Object? error, {
    required bool again,
  }) async {
    final status = error is PaymentGatewayException ? error.status : null;
    final refused =
        error == null ||
        error is ArgumentError ||
        status != null &&
            status >= 400 &&
            status < 500 &&
            !const {408, 409, 425}.contains(status);
    final answered =
        error != null && (refused || status != null && status >= 500);
    try {
      await DB.transaction(() async {
        final row = await _row(gateway, request.orderId, lock: true);
        if (row == null ||
            _Attempt.of(row)?.turn != attempt.turn ||
            !PaymentRecord.fromRow(row).starting) {
          return;
        }
        final own = DB.table(transactionsTable).where('id', row['id']);
        if (refused && !again) {
          await own.delete();
        } else {
          // Whoever waits for this call goes on.
          final next = (answered ? _Attempt.fresh() : attempt).ended();
          await own.update({'metadata': next.metadata(request.metadata)});
        }
      });
    } on Object catch (failure) {
      // [error] is what the caller has to know; payment:check ends the row.
      Container.currentOrNull?.tryMake<Logger>()?.warning(
        'The record of a payment that did not start stays: $failure',
        {'gateway': gateway, 'order_id': request.orderId},
      );
    }
  }

  /// Writes the gateway's answer into the row of [attempt], or a new row when
  /// that is gone. The status stays: a notification can have come first.
  /// When another call has taken over meanwhile, answers its checkout, or
  /// throws when that has none or another amount: the page of this one must
  /// not be paid beside it.
  Future<PaymentCheckout?> _record(
    PaymentRequest request,
    PaymentCheckout checkout,
    String gateway,
    _Attempt attempt,
  ) => DB.transaction(() async {
    final row = await _row(gateway, request.orderId, lock: true);
    if (row == null) {
      await _insert(request, checkout, gateway, attempt);
      return null;
    }
    final held = _Attempt.of(row);
    final payment = PaymentRecord.fromRow(row);
    final same = _sameAmount(payment, request);
    if (held?.turn != attempt.turn) {
      if (held?.checkout case final other?
          when same && payment.status == PaymentStatus.pending) {
        return other;
      }
      throw _Superseded(request.orderId, checkout.reference);
    }
    // One that is paid keeps the reference it was paid with: an earlier attempt
    // may have made that payment.
    final paid =
        payment.status == PaymentStatus.paid ||
        payment.status == PaymentStatus.refunded;
    await DB.table(transactionsTable).where('id', row['id']).update({
      'gateway_reference': paid
          ? payment.reference ?? checkout.reference
          : checkout.reference,
      'metadata': attempt.metadata(request.metadata, checkout),
      'updated_at': Clock.now().toUtc(),
    });
    return null;
  });

  Future<void> _insert(
    PaymentRequest request,
    PaymentCheckout? checkout,
    String gateway,
    _Attempt attempt,
  ) async {
    final now = Clock.now().toUtc();
    await DB.table(transactionsTable).insert({
      'order_id': request.orderId,
      'gateway': gateway,
      'gateway_reference': checkout?.reference,
      'amount': request.amount,
      'currency': request.currency.toUpperCase(),
      'status': PaymentStatus.pending.name,
      'payer_email': request.customer?.email,
      'payer_name': request.customer?.name,
      'metadata': attempt.metadata(request.metadata, checkout),
      'created_at': now,
      'updated_at': now,
    });
  }

  /// The payment of [orderId], if recorded: at [gateway], or else the one
  /// that has an answer, when one gateway gave none and another was asked.
  Future<PaymentRecord?> find(String orderId, {String? gateway}) async {
    var query = DB.table(transactionsTable).where('order_id', orderId);
    if (gateway != null) {
      query = query.where('gateway', gateway);
    }
    final payments = [
      for (final row in await query.orderBy('id').get())
        if (row['order_id'] == orderId) PaymentRecord.fromRow(row),
    ];
    return payments.where((payment) => !payment._noAnswer).firstOrNull ??
        payments.firstOrNull;
  }

  /// Verifies a webhook for [gateway] and applies it. Order and event ids
  /// longer than 255 Unicode characters receive a 400 before storage. A
  /// gateway without its keys is a 503, so that it sends the notification
  /// again; the log names the settings that are missing.
  Future<PaymentOutcome> handleWebhook(String gateway, Request request) async {
    final PaymentGateway verifier;
    try {
      verifier = this.gateway(gateway);
    } on ConfigException catch (error, stack) {
      Error.throwWithStackTrace(
        ServiceUnavailableHttpException('Service Unavailable', error),
        stack,
      );
    }
    final event = await verifier.parseWebhook(request);
    if (!_identifiersFit(event)) {
      throw const BadRequestHttpException(
        'Payment identifiers must not exceed 255 characters.',
      );
    }
    return apply(event);
  }

  static bool _identifiersFit(PaymentEvent event) =>
      event.eventId.runes.take(256).length <= 255 &&
      event.orderId.runes.take(256).length <= 255;

  static String _logPayload(Map<String, Object?> raw) {
    final payload = jsonEncode(raw);
    final bytes = utf8.encode(payload).length;
    return bytes <= 65535
        ? payload
        : jsonEncode({'truncated': true, 'bytes': bytes});
  }

  /// Asks the gateway about [orderId] and applies the answer (for
  /// missed webhooks: `dartisan payment:check`).
  ///
  /// A payment that is [PaymentRecord.starting] and that the gateway does
  /// not know, or cannot look up by the order (Stripe), stays so for a day
  /// and an hour, in which its page can still be paid, and is `failed` after
  /// that, with [PaymentFailed]. Should it be paid after all, it is `paid`.
  Future<PaymentOutcome> reconcile(String orderId, {String? gateway}) async {
    final record = await find(orderId, gateway: gateway);
    if (record == null) {
      return PaymentOutcome.unknownOrder;
    }
    if (record.starting) {
      return _reconcileStarting(record);
    }
    final PaymentEvent event;
    try {
      event = await this
          .gateway(record.gateway)
          .status(orderId, reference: record.reference);
    } on ArgumentError catch (error) {
      if (record.reference != null || !_needsReference(error)) {
        rethrow;
      }
      // Given up, and the gateway needs the reference that nobody has.
      return PaymentOutcome.unchanged;
    }
    return apply(event);
  }

  /// Whether [error] is the one of [PaymentGateway.status] without the
  /// reference it needs.
  static bool _needsReference(ArgumentError error) =>
      error.name == 'reference' && error.invalidValue == null;

  Future<PaymentOutcome> _reconcileStarting(PaymentRecord record) async {
    PaymentEvent? event;
    try {
      event = await gateway(record.gateway).status(record.orderId);
    } on ArgumentError catch (error) {
      if (!_needsReference(error)) {
        rethrow;
      }
      // Nobody has it.
    } on PaymentGatewayException catch (error) {
      if (error.status case final status? when status != 404) {
        rethrow;
      }
    }
    if (event != null &&
        (event.status != PaymentStatus.pending || event.reference != null)) {
      return apply(event);
    }
    final row = (await _row(record.gateway, record.orderId))!;
    final attempt = _Attempt.of(row);
    final asked = row['updated_at'];
    final since = asked is DateTime ? asked.toUtc() : parseDateTime(asked);
    if (attempt == null ||
        since == null ||
        Clock.now().difference(since) <
            _Attempt.life + const Duration(hours: 1)) {
      return PaymentOutcome.unchanged;
    }
    final elsewhere = await find(record.orderId);
    return _apply(
      // Another gateway has the payment: the order did not fail.
      announce: elsewhere == null || elsewhere._noAnswer,
      judged: attempt,
      PaymentEvent(
        gateway: record.gateway,
        eventId: 'start:${attempt.key}:failed',
        orderId: record.orderId,
        status: PaymentStatus.failed,
        amount: null,
        raw: const {'reason': 'The gateway was asked and gave no answer.'},
      ),
    );
  }

  /// An error in the log for what a person has to look at, once it is on
  /// record.
  static Future<void> _alert(
    String message,
    PaymentRecord payment,
    PaymentEvent event, {
    Map<String, Object?> context = const {},
  }) => DB.afterCommit(
    () => Container.currentOrNull?.tryMake<Logger>()?.error(
      message,
      context: {
        'gateway': event.gateway,
        'order_id': event.orderId,
        'event_id': event.eventId,
        'event_reference': event.reference,
        'event_amount': event.amount,
        'event_currency': event.currency,
        'reference': payment.reference,
        'amount': payment.amount,
        'currency': payment.currency,
        'status': payment.status.name,
        ...context,
      },
    ),
  );

  /// The payments that are [PaymentRecord.starting] for longer than
  /// [olderThan], the oldest first: for [reconcile], from a schedule.
  Future<List<PaymentRecord>> starting({
    Duration olderThan = const Duration(minutes: 15),
  }) async {
    final rows = await DB
        .table(transactionsTable)
        .where('status', PaymentStatus.pending.name)
        .whereNull('gateway_reference')
        .where('updated_at', '<', Clock.now().toUtc().subtract(olderThan))
        .orderBy('id')
        .get();
    return [
      for (final row in rows)
        if (PaymentRecord.fromRow(row) case final payment when payment.starting)
          payment,
    ];
  }

  /// Applies a verified event, exactly once: in one transaction, the event
  /// id goes into the idempotency log, the payment row is locked, its
  /// currency and amount compared with the event's, and its status moved
  /// when the move is possible. Only an event that moved the payment counts
  /// as handled: a second delivery of it is a [PaymentOutcome.duplicate],
  /// while one that found no order, no change or another amount is looked
  /// at again when it comes back (a notification can arrive before its
  /// order is stored). An event without a currency is compared by amount
  /// only.
  ///
  /// An event with a [PaymentEvent.checkoutReference] can be about another
  /// payment of the order than the one on record. When that is paid and the
  /// record is not, it takes its place, with its reference; when both are, the
  /// record stays and [PaymentPaidTwice] is dispatched; anything else about it
  /// is [PaymentOutcome.ignored].
  ///
  /// Deliveries of one event at once wait for each other on the log
  /// row; should the database still report a deadlock or a serialization
  /// failure, the transaction runs again, up to three times. Events are
  /// dispatched after the commit. Order and event ids longer than 255
  /// Unicode characters throw [ArgumentError] before database access.
  /// Log payloads larger than 65,535 UTF-8 bytes store a size marker;
  /// [PaymentEvent.raw] remains intact.
  Future<PaymentOutcome> apply(PaymentEvent event) => _apply(event);

  /// [apply]; without [announce] no event is dispatched. An event that is not
  /// the gateway's but follows from the attempt [judged] changes nothing when
  /// that has an answer by now, or another attempt has taken its place.
  Future<PaymentOutcome> _apply(
    PaymentEvent event, {
    bool announce = true,
    _Attempt? judged,
  }) {
    if (!_identifiersFit(event)) {
      throw ArgumentError(
        'Payment identifiers must not exceed 255 characters.',
      );
    }
    final payload = _logPayload(event.raw);
    return DB.transaction(() async {
      final now = Clock.now().toUtc();
      QueryBuilder log() => DB
          .table(webhookLogTable)
          .where('gateway', event.gateway)
          .where('event_id', event.eventId);
      // An event id made of the order's is found as loosely as that is
      // ([_look]): the log row of another order says nothing of this one,
      // and is left alone.
      var logged = true;
      Future<void> handled() async {
        if (logged) {
          await log().update({'processed': true});
        }
      }

      try {
        // A savepoint: a known event fails only this insert.
        await DB.transaction(
          () => DB.table(webhookLogTable).insert({
            'gateway': event.gateway,
            'event_id': event.eventId,
            'order_id': event.orderId,
            'payload': payload,
            'processed': false,
            'created_at': now,
            'updated_at': now,
          }),
        );
      } on UniqueConstraintViolationException {
        final seen = await log().lockForUpdate().first();
        if (seen == null) {
          // The row that clashed is not this event's (the delivery that wrote
          // it rolled back, or another unique index): not applied, so not a
          // duplicate. An error answers 5xx and the gateway sends it again.
          throw StateError(
            'The webhook log has no row for ${event.gateway} event '
            '${event.eventId} after a unique violation; not applied.',
          );
        }
        logged =
            seen['event_id'] == event.eventId ||
            seen['order_id'] == event.orderId;
        if (logged) {
          if (_isTrue(seen['processed'])) {
            return PaymentOutcome.duplicate;
          }
          await log().update({'payload': payload, 'updated_at': now});
        }
      }

      final next = event.status;
      if (next == null) {
        // Also without an order: nothing would come of it once it is stored.
        return PaymentOutcome.ignored;
      }
      final (:row, :other) = await _look(
        event.gateway,
        event.orderId,
        lock: true,
      );
      if (row == null) {
        if (other != null) {
          final neighbour = PaymentRecord.fromRow(other);
          await _alert(
            'Payment notification for an order without a record, whose id the '
            'database takes for that of another order: not applied',
            neighbour,
            event,
            context: {'order_on_record': neighbour.orderId},
          );
        }
        return PaymentOutcome.unknownOrder;
      }
      final payment = PaymentRecord.fromRow(row);
      if (judged != null &&
          (!payment.starting || _Attempt.of(row)?.key != judged.key)) {
        return PaymentOutcome.unchanged;
      }
      final amount = event.amount;
      final currency = event.currency;
      final another =
          event.checkoutReference != null &&
          payment.reference != null &&
          event.checkoutReference != payment.reference;
      if (another && next != PaymentStatus.paid) {
        // The customer can still pay the one on record, or has.
        return PaymentOutcome.ignored;
      }
      if ((currency != null &&
              currency.toUpperCase() != payment.currency.toUpperCase()) ||
          (amount != null &&
              toMinorUnits(amount, payment.currency) !=
                  toMinorUnits(payment.amount, payment.currency))) {
        await _alert(
          'Payment notification with another amount or currency: not applied',
          payment,
          event,
        );
        await Event.dispatchAfterCommit(PaymentAmountMismatch(payment, event));
        return PaymentOutcome.amountMismatch;
      }
      if (another &&
          (payment.status == PaymentStatus.paid ||
              payment.status == PaymentStatus.refunded)) {
        // Handled: the same notification again is no third payment.
        await handled();
        await _alert(
          'Order paid twice: another payment than the one on record is paid '
          'too, and one of them has to be refunded',
          payment,
          event,
        );
        await Event.dispatchAfterCommit(PaymentPaidTwice(payment, event));
        return PaymentOutcome.unchanged;
      }
      // What the checkout's answer would have told, at once; or the payment of
      // the order that was paid in place of the one on record, below, when the
      // status moves too.
      final reference = payment._noAnswer || another
          ? event.checkoutReference ?? event.reference ?? payment.reference
          : payment.reference;
      if (payment.starting && reference != payment.reference) {
        await DB.table(transactionsTable).where('id', payment.id).update({
          'gateway_reference': reference,
          'updated_at': now,
        });
      }
      if (payment.status == next) {
        return PaymentOutcome.unchanged;
      }
      if (!payment.status.canMoveTo(next)) {
        return PaymentOutcome.ignored;
      }
      await handled();
      final paidAt = next == PaymentStatus.paid
          ? (event.occurredAt ?? now).toUtc()
          : payment.paidAt;
      await DB.table(transactionsTable).where('id', payment.id).update({
        'status': next.name,
        'gateway_reference': reference,
        'payment_type': event.paymentType ?? payment.paymentType,
        'paid_at': paidAt,
        'updated_at': now,
      });
      final updated = PaymentRecord(
        id: payment.id,
        orderId: payment.orderId,
        gateway: payment.gateway,
        reference: reference,
        amount: payment.amount,
        currency: payment.currency,
        status: next,
        paymentType: event.paymentType ?? payment.paymentType,
        paidAt: paidAt,
        metadata: payment.metadata,
      );
      if (!announce) {
        return PaymentOutcome.applied;
      }
      await switch (next) {
        PaymentStatus.paid => Event.dispatchAfterCommit(
          PaymentPaid(updated, event),
        ),
        PaymentStatus.failed => Event.dispatchAfterCommit(
          PaymentFailed(updated, event),
        ),
        PaymentStatus.expired => Event.dispatchAfterCommit(
          PaymentExpired(updated, event),
        ),
        PaymentStatus.refunded => Event.dispatchAfterCommit(
          PaymentRefunded(updated, event),
        ),
        PaymentStatus.pending => Future<void>.value(),
      };
      return PaymentOutcome.applied;
    }, attempts: 3);
  }
}

/// A boolean column as the drivers return it (`true`, or `1` from SQLite
/// and MySQL).
bool _isTrue(Object? value) => value == true || value == 1;

/// The payments facade.
abstract final class Payment {
  /// The payment manager of the current container.
  static PaymentManager get manager => App.make<PaymentManager>();

  /// The gateway [name] (`PAYMENT_GATEWAY` when null).
  static PaymentGateway gateway([String? name]) => manager.gateway(name);

  /// Starts a payment and records it as pending.
  static Future<PaymentCheckout> checkout(
    PaymentRequest request, {
    String? gateway,
  }) => manager.checkout(request, gateway: gateway);

  /// The payment with [orderId], or null.
  static Future<PaymentRecord?> find(String orderId) => manager.find(orderId);

  /// Records gateway calls instead of making them (Laravel's fakes).
  static FakePaymentGateway fake() => manager.installFake();

  /// `POST <path>/{gateway}`: verifies and applies the gateway's
  /// notifications, answering with what happened (`{"status": …}`).
  ///
  /// - [unknownOrderStatus] (409 by default) for a notification about an
  ///   order not stored yet: Stripe, Midtrans and Xendit send a
  ///   notification again only after a non-2xx answer, so the payment is
  ///   applied once its order exists. Midtrans retries a status outside
  ///   its table (409 among them) five times, 400 and 404 twice and 500
  ///   once (https://docs.midtrans.com/reference/best-practices-to-handle-notification).
  ///   An order that is not this application's (a gateway account shared
  ///   with another system) is then retried until the gateway gives up;
  ///   pass 200 to acknowledge such orders.
  /// - 200 for every other outcome: `applied`, `duplicate`, `unchanged`,
  ///   `ignored`, and `amountMismatch` (whose alert is
  ///   [PaymentAmountMismatch]). Another delivery of an `amountMismatch`
  ///   notification is checked again and raises the alert again, so its
  ///   listeners should be idempotent.
  /// - 401 for a bad signature, 400 for a malformed notification, 404 for
  ///   an unknown gateway.
  /// - 503 while a setting of the gateway is missing in `.env`: the log names
  ///   it, and the gateway sends the notification again (Midtrans four times,
  ///   but once after a 500).
  static void webhookRoutes(
    Router router, {
    String path = '/payments/webhook',
    List<Object> middleware = const [],
    int unknownOrderStatus = 409,
  }) {
    if (unknownOrderStatus < 200 || unknownOrderStatus > 599) {
      throw ArgumentError.value(
        unknownOrderStatus,
        'unknownOrderStatus',
        'must be an HTTP status from 200 to 599',
      );
    }
    router.group((r) {
      r
          .post('$path/{gateway}', (Request request) async {
            final outcome = await manager.handleWebhook(
              request.param<String>('gateway'),
              request,
            );
            return Response.json(
              {'status': outcome.name},
              status: outcome == PaymentOutcome.unknownOrder
                  ? unknownOrderStatus
                  : 200,
            );
          })
          .name('payments.webhook');
    }, middleware: middleware);
  }
}
