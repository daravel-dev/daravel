# Payments

`daravel_payments` takes payments through Midtrans, Xendit or Stripe behind
one API, and applies their notifications exactly once: only from the
gateway, only for the amount ordered, never twice, never backwards.

```bash
dartisan pub:add payments
```

```dart
// bootstrap/app.dart
import 'package:daravel_payments/daravel_payments.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withPayments()          // POST /payments/webhook/{gateway}
    // ...
    .create();
```

Add `CreatePaymentTables()` to `bootstrap/migrations.dart` and migrate. It
creates `payment_transactions` (one row per order and gateway) and
`payment_webhook_logs` (one row per notification handled).

```dotenv
PAYMENT_GATEWAY=midtrans          # the default gateway
MIDTRANS_SERVER_KEY=SB-Mid-server-...
MIDTRANS_IS_PRODUCTION=false
XENDIT_SECRET_KEY=xnd_development_...
XENDIT_WEBHOOK_TOKEN=...          # Dashboard → Webhooks → verification token
STRIPE_SECRET=sk_test_...
STRIPE_WEBHOOK_SECRET=whsec_...
```

The keys never reach a response or a log: the configuration exposes only
whether each gateway is configured.

## Taking a payment

<!-- include: packages/daravel_payments/test/guide_examples_test.dart#payments-checkout -->
```dart
// routes/api.dart
void checkoutRoutes(Router router) {
  router.post('/checkout', (request) async {
    final user = await request.user<User>() ?? abort(401);
    final data = await request.validate({
      'order_id': Rules.required().integer(),
    });
    final order = await Order.findOrFail(data.integer('order_id'));
    final checkout = await Payment.checkout(
      PaymentRequest(
        orderId: order.number, // unique: gateways key on it
        amount: order.total, // 150000 rupiah, 19.99 dollars
        items: [PaymentItem(name: order.title, price: order.total)],
        customer: PaymentCustomer(name: user.name, email: user.email),
        methods: ['qris', 'gopay'], // the gateway's own names
        successUrl: 'https://shop.example/thanks',
      ),
      gateway: 'midtrans', // PAYMENT_GATEWAY when left out
    );
    return checkout.toJson(); // redirect_url, token (Snap.js)
  });
}
```
<!-- /include -->

`amount` is in the currency's main unit; each gateway converts it as its
API expects (Stripe's minor units, Midtrans' whole rupiah). None is rounded:
an `amount`, or the price of an item, with more decimals than the currency or
the gateway takes is an `ArgumentError` that names it (two decimals, none for a
currency like JPY, and whole rupiah at Midtrans). The `items` have to
add up to it, a shipping cost included: Stripe charges the sum of
the items, so another `amount` is an `ArgumentError` before Stripe is asked
(leave `items` out for one line of the whole amount), and Midtrans refuses it. The payment is
recorded as `pending` before the gateway is asked, and completed with its
answer. A guest gets a 401, and an `order_id` that is
missing or names no order a 422 or a 404, before any gateway is called.

| Gateway | Starts | The customer pays on |
|---|---|---|
| Midtrans | a Snap transaction | `redirect_url`, or Snap.js with `token` and your client key |
| Xendit | an invoice (`/v2/invoices`) | `redirect_url` (the invoice page) |
| Stripe | a Checkout Session | `redirect_url` (Stripe Checkout) |

Xendit's invoices are what it now calls its legacy payment links, next to
Payment Sessions; they remain fully supported.

Call `Payment.checkout` after a transaction. Inside one, on any connection, it
throws a `StateError` before the gateway is asked: a gateway takes no part in a
rollback, so the customer could pay for an order that is not there. Save the
order in `DB.transaction` and start the payment once that has returned:

```dart
final order = await DB.transaction(() => placeOrder(cart));
final checkout = await Payment.checkout(
  PaymentRequest(orderId: order.number, amount: order.total),
);
```

Code that may run inside a transaction of its caller can wait for the commit with
`DB.afterCommit(() async { ... })`. That follows the transaction it
is called in, on whatever connection, and an error of the checkout then
reaches the caller of a transaction that has committed. Work that goes on after a transaction ended
without a commit (its `timeout` passed, it was cancelled) is refused too. The transaction of a `refreshDatabase` test does
not count.

What becomes of a checkout that does not end well:

- **The gateway does not answer, or the process ends first.** The record stays,
  `pending` with `starting` true and without a reference, and a notification for
  the order applies to it. Let the customer try again with the same order:
  Stripe gets the same `Idempotency-Key` and gives the session it has made, an
  invoice that Xendit has is found by the order (when that one is paid already,
  the payment is recorded as paid, no other is made, and the try is refused as for
  any paid order; Xendit shows a refunded invoice as paid), and Midtrans replaces the token
  of an order as long as no payment method was chosen. On a route with
  [`.idempotent()`](routing.md#safe-retries) a 5xx your application answered
  with stays the answer to that `Idempotency-Key`: the client sends a new one
  with that try.
- **The gateway refuses the payment** (a 4xx other than 408, 409 and 425): no
  record is left, unless an earlier attempt for the order had no answer.
- **The customer asks again** after a checkout that went well: the same
  `redirect_url` for a day, without asking the gateway, also when the items, the
  methods or the URLs are others now. A second click while the gateway is being
  asked waits for that answer, up to 40 seconds (80 when that call first searches
  Xendit for an earlier invoice). A call whose request takes longer
  than 40 seconds can be overtaken: it gives the other call's checkout, or throws a
  `DaravelException` when that has none of its amount. When the order is paid
  or over, when that day has passed or when the amount is another one,
  `UniqueConstraintViolationException` is thrown before the gateway is asked:
  use a new order id then. An attempt without an answer takes another amount; if
  the first page was made and is paid, that is a `PaymentAmountMismatch`.
- **The route's timeout ends first.** `HTTP_REQUEST_TIMEOUT` is 30 seconds by
  default, so a click that waits longer gets a `503`, the first as well as the
  second. The first call goes on all the same and records the gateway's answer.
  Tell the customer to try again in a moment, with the same order: once the
  gateway has answered, they get the page of the first call. On a route with
  `.idempotent()` that try needs a new key, as above. To let a click wait, give
  the route more time, `.timeout(const Duration(seconds: 90))`, and the proxy in
  front of it as well.
- **You ask another gateway** after one that did not answer: each has its own
  record, and `Payment.find` gives the one with an answer.
- **The database fails once the gateway has answered.** Unless more than 40
  seconds have passed, after which another call may have its page out and a
  `DaravelException` is thrown, you still get the
  checkout, and an error in the log, `Payment started, but the answer of the
  gateway is not recorded`, has the gateway, the order id and the gateway's
  reference. The record from before the question finds the order.

## Notifications

Set each gateway's notification URL to `https://<your app>/payments/webhook/<gateway>`:
`/payments/webhook/midtrans`, `/xendit` or `/stripe`. Every notification is:

1. **Verified.** Midtrans: `signature_key` must be
   `SHA512(order_id + status_code + gross_amount + server key)`. Xendit:
   the `x-callback-token` header must be your verification token. Stripe:
   a `v1` signature in `Stripe-Signature` must be the HMAC-SHA256 of
   `<timestamp>.<body>` with the endpoint secret, and the timestamp must
   be within five minutes. Comparisons take constant time. Anything else
   gets 401 and changes nothing. Each verified Midtrans notification
   triggers a [status API lookup](https://docs.midtrans.com/reference/get-transaction-status)
   for its authenticated `order_id`. A missing transaction (code 404,
   without a transaction status) triggers one further lookup using the
   notification's `transaction_id`, supporting DANA and BI SNAP. Both
   lookup paths require an answer for the authenticated order, with a
   nonempty transaction id and status, and code 2xx or 407 with `expire`.
   The API supplies the event id, status, amount, currency, time and raw
   payload. Invalid answers, a paid answer without a readable
   `gross_amount`, or two missing answers produce 5xx without applying or
   logging an event, so Midtrans sends the notification again. Direct
   `status(orderId, reference:)` calls look the order up by `reference`
   when Midtrans does not know it by its id, and return `pending` when
   neither is known; a paid answer without a readable amount throws
   `PaymentGatewayException` there too, so reconciling never pays without
   comparing the amount. A notification without its `transaction_id`, with
   a `transaction_id` over 255 characters, with `.` or `..` as its order
   or transaction id, or with a field that should be text and is not, gets
   400 before any lookup.
   Per order, one batch of lookups runs at a time and one waits: arrivals
   during a batch join the waiting one. A batch looks the order up once
   and, when Midtrans does not know it by its id, each distinct
   `transaction_id` of the batch in turn, so each notification gets the
   answer for its own transaction: at most 1 + 4 outgoing calls per batch.
   A fifth distinct `transaction_id` while the waiting batch is full is
   answered 429 with `Retry-After: 1`, which Midtrans retries. Each
   notification about another order makes its own call;
   `HTTP_MAX_IN_FLIGHT` (no limit until you set it) bounds how many run at once. Completed answers are
   not cached. A sender holding one validly signed notification for an
   order can keep those four places full with forged transaction ids:
   measured with eight senders, valid deliveries 150 ms apart were all
   answered 429 while the flood lasted and applied once it stopped
   (Midtrans retries 429). Configure an ingress rate limit through
   `withPayments(middleware: ...)` and account for outbound status
   calls and gateway availability; with `throttle` there, the 429 answers
   count against its quota like any other request.
   Allow outbound HTTPS to `api.midtrans.com` and, for checkouts,
   `app.midtrans.com` in production, or `api.sandbox.midtrans.com` and
   `app.sandbox.midtrans.com` in the sandbox.
2. **Applied once.** Its id goes into `payment_webhook_logs` (unique per
   gateway), in the same transaction as the change. Once a notification
   has moved the payment, a retry answers `{"status": "duplicate"}` and
   does nothing. One that moved nothing (`unknownOrder`, `unchanged`,
   `ignored`, `amountMismatch`) is looked at again when it comes back, so
   a notification that arrives before its order is stored applies on the
   gateway's retry. A Midtrans id holds the order, the transaction, the
   status and `fraud_status`: a card `capture` held for review
   (`challenge`) and the same `capture` once accepted are two
   notifications, and a notification of one order is never taken for
   another's.
3. **Checked.** The payment row is locked; a notification for another
   currency or another amount changes nothing, dispatches
   `PaymentAmountMismatch` and leaves an error in the log. Without a
   currency, only the amount is compared.
4. **Moved forward only.** `pending` → `paid`, `failed`, `expired`, `refunded`;
   `failed` or `expired` → `paid` (a late settlement); `paid` →
   `refunded`. A late `pending` after `paid` is ignored. Only Midtrans tells of
   a refund, of the whole amount: one made at Stripe or Xendit, or a part of
   the amount, changes nothing here and dispatches no `PaymentRefunded`.
5. **Matched to the payment on record.** An order can have two payments at
   Stripe or Xendit, for example when the answer to the first checkout was
   lost. When the other one is paid first, it takes the place of the one on
   record. When it `failed` or `expired`, nothing changes, unless the record has
   no answer of its gateway yet: then the order alone decides. When both are
   paid, the record stays, `PaymentPaidTwice` is dispatched and an error is
   logged: refund one of them. The event can come more than once for one second
   payment, so a listener that refunds must do so once for each
   `event.checkoutReference`. Midtrans names a payment differently at the checkout and
   in the notification, so there the order alone decides, and also for a
   gateway of your own unless its events set `checkoutReference`.

Order and event identifiers are limited to 255 Unicode characters:
webhooks receive 400 when they exceed this, while application calls to
`Payment.checkout` and `Payment.manager.apply` throw `ArgumentError`
before the gateway or the database is reached. A Midtrans event id holds
the order id, the transaction id and the status, so with Midtrans an
order id stays well under that: Midtrans itself allows 50 characters for
a Snap order id (`transaction_details.order_id`,
https://docs.midtrans.com/reference/json-objects). On MySQL and MariaDB,
event ids of one order that differ only in letter case are one event under the
default collation, while PostgreSQL and SQLite keep them apart. There, order ids
at one gateway must differ in more than letter case, accents or spaces at the end:
`Payment.checkout` refuses the second one with a `DaravelException`, and a
notification for it is an `unknownOrder` with an error in the log.
The JSON log payload is stored intact up to 65,535 UTF-8 bytes; larger
payloads store only `{"truncated":true,"bytes":N}`. The event passed to
application listeners retains its raw payload. No schema migration is needed.

Events are dispatched after the commit, so a listener sees the stored
payment. They are dispatched once and not kept: when the process ends between the
commit and your listener, when the database's answer to the commit is lost, or when
the listener fails, the payment is `paid` and no notification brings the event
again. Let a scheduled job, every hour say, look for payments in
`payment_transactions` that are `paid` while their order is not, and do for them
what the listener does:

<!-- include: packages/daravel_payments/test/guide_examples_test.dart#payments-listeners -->
```dart
// bootstrap/app.dart: .withEvents(paymentListeners)
void paymentListeners(EventDispatcher events) {
  events
    ..listen<PaymentPaid>((paid) async {
      await Order.where(Order.cols.number.eq(paid.payment.orderId))
          .update({'status': 'paid'});
    })
    ..listen<PaymentAmountMismatch>(
      (e) =>
          Log.error('Amount mismatch', context: {'order': e.payment.orderId}),
    );
}
```
<!-- /include -->

A notification for an order not stored yet (`unknownOrder`) is answered
409: Stripe, Midtrans and Xendit send a notification again only after a
non-2xx answer, so it applies once the order exists. On a gateway account
shared with another system, notifications for its orders are then retried
until the gateway gives up, and show as failed in its dashboard; pass
`withPayments(unknownOrderStatus: 200)` to answer them 200 as before. The
answer is 200 in every other case (`applied`, `duplicate`, `unchanged`,
`ignored`, `amountMismatch`). An `amountMismatch` notification delivered
again is checked again and dispatches `PaymentAmountMismatch` again, so
its listeners should be idempotent. An order that was paid
twice answers `unchanged`.

A notification of a gateway whose keys are not all in `.env` is answered
503, which the gateways retry (Midtrans four times), and the log names the
setting that is missing: `The stripe gateway needs STRIPE_WEBHOOK_SECRET in
.env.`

## Reconciling

A notification can get lost. `dartisan payment:check ORDER-42` asks the
gateway for the payment's status and applies it the same way.

Midtrans makes a transaction only when the customer has chosen a payment method
on the Snap page. Of one who left before that it knows nothing: no notification
comes, `payment:check` finds no change, and the payment stays `pending`.
`PaymentExpired` does not come there, so give the stock back yourself, but only
when nobody can pay any more: how long the page can be paid is a setting of your
Midtrans account, and a method chosen in its last minute has a time of its own
after that. A payment can be `pending` for another reason, such as a lost
notification: run `payment:check` for the order first. Should one be paid after
all, `PaymentPaid` comes for an order that you have ended: look at the order in
its listener, and refund what you cannot deliver.

With
Midtrans, the order is looked up by its id and, when Midtrans does not know
it, by the stored reference: for an order paid through Snap that never got
a notification, that reference is the Snap token, which costs one more call
answered 404. A reconciled Midtrans event id is
`status:<order>:<transaction>:<status>[:<fraud_status>]`, at most 255
characters, so the order id may hold 238 characters when Midtrans does not
know the order, 200 with a 36-character transaction id and `settlement`,
and 193 when a fraud status follows. Add
`...paymentCommands` from `package:daravel_payments/commands.dart` to
`bootstrap/commands.dart`.

`dartisan payment:check --starting` checks every payment that was started over
15 minutes ago and has no answer of its gateway: run it every hour from cron or
a schedule. One that the gateway knows by the order id is brought up to date.
Any other stays `pending` for 25 hours, as long as its page could be paid, and is
`failed` then, with a `PaymentFailed` event unless another gateway has a payment
for the order; should it be paid after all, the
notification makes it `paid`. Stripe finds a session only by its own id, so
there a payment without an answer is brought up to date by its notification
alone.

## Testing

<!-- include: packages/daravel_payments/test/guide_examples_test.dart#payments-testing -->
```dart
final fake = Payment.fake();
(await client.post('/checkout', json: {'order_id': 42})).assertOk();
fake.assertCreated((request) => request.amount == 150000);

// What the application does once paid:
await Payment.manager.apply(
  fake.named('midtrans').event('ORDER-42', PaymentStatus.paid),
);
```
<!-- /include -->

Here `client` is a `TestClient` for a signed-in user: `/checkout` answers
401 to a guest.

The package's own tests check the signatures against values computed with
`sha512sum` and `openssl`, and run against the Midtrans sandbox when
`MIDTRANS_SERVER_KEY` holds a sandbox key (`dart test --tags integration`).

Tests delivering real Midtrans webhook shapes must fake
`api.sandbox.midtrans.com/v2/*/status` as well as Snap checkout creation.
Return the requested order, transaction id, status, code and amount from
that fake; use `Payment.fake()` when testing application behavior alone.
