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
API expects (Stripe's minor units, Midtrans' whole rupiah). The payment is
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

Call `Payment.checkout` after a transaction, not inside it: save the order in
`DB.transaction`, and start the payment once that has returned, or in
`DB.manager.afterCommit`. A gateway takes no part in a rollback, so a payment started
inside is there even when the order is not.

What becomes of a checkout that does not end well:

- **The gateway does not answer, or the process ends first.** The record stays,
  `pending` with `starting` true and without a reference, and a notification for
  the order applies to it. Let the customer try again with the same order:
  Stripe gets the same `Idempotency-Key` and gives the session it has made, an
  invoice that Xendit has is found by the order, and Midtrans replaces the token
  of an order as long as no payment method was chosen. On a route with
  [`.idempotent()`](routing.md#safe-retries) an error your application answered
  with stays the answer to that `Idempotency-Key`: the client sends a new one
  with that try.
- **The gateway refuses the payment** (a 4xx other than 408, 409 and 425): no
  record is left, unless an earlier attempt for the order had no answer.
- **The customer asks again** after a checkout that went well: the same
  `redirect_url` for a day, without asking the gateway, also when the items, the
  methods or the URLs are others now. A second click while the gateway is being
  asked waits for that answer, up to 40 seconds (80 when that call first searches
  Xendit for an earlier invoice); inside a transaction it throws
  `UniqueConstraintViolationException` at once. A call whose request takes longer
  than 40 seconds can be overtaken: it gives the other call's checkout, or throws a
  `DaravelException` when that has none of its amount. When the order is paid
  or over, when that day has passed or when the amount is another one,
  `UniqueConstraintViolationException` is thrown before the gateway is asked:
  use a new order id then. An attempt without an answer takes another amount; if
  the first page was made and is paid, that is a `PaymentAmountMismatch`.
- **You ask another gateway** after one that did not answer: each has its own
  record, and `Payment.find` gives the one with an answer.

In a transaction the record is only as good as the transaction:

- **The transaction is given up**, by a cancel (a request past its timeout with
  `HTTP_CANCEL_ON_TIMEOUT=enforce`), by its `timeout`, or by a [rule of
  `DB.transaction`](database.md#querying) (a callback's transaction that holds up
  other work for ten seconds, a nested one left open), or its commit fails, also after the checkout has
  returned: the payment is recorded after the rollback, with a warning in the
  log. Not when the process ends first, as `queue:work` does after a job that
  timed out and has tries left. The order and everything else the transaction wrote are
  gone. A `paid` notification then still answers `applied`, marks the payment
  paid and dispatches `PaymentPaid`, but your listener finds no order: check that
  its update changed a row, and refund or repair when it did not.
- **That record cannot be written** (the database is gone): an error in the log,
  `Payment made at the gateway but not recorded`, has the gateway, the order id
  and the gateway's reference. Notifications for it are answered 409.
- **Your own code rolls the transaction back** after the checkout, by throwing,
  which includes an error of a nested `DB.transaction` that it does not catch: the record goes with it, and notifications for the order are answered 409.
- **The transaction is tried again** (`attempts:`): each attempt asks the gateway
  for a payment of its own, and only the record of the last one stays. For an
  attempt that failed at its commit, a warning in the log names the payment; for
  one whose body threw (a deadlock at a later query), nothing does.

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
   `HTTP_MAX_IN_FLIGHT` bounds how many run at once. Completed answers are
   not cached. A sender holding one validly signed notification for an
   order can keep those four places full with forged transaction ids:
   measured with eight senders, valid deliveries 150 ms apart were all
   answered 429 while the flood lasted and applied once it stopped
   (Midtrans retries 429). Configure an ingress rate limit through
   `Payment.webhookRoutes(middleware: ...)` and account for outbound status
   calls and gateway availability; with `throttle` there, the 429 answers
   count against its quota like any other request.
   Allow outbound HTTPS to `api.midtrans.com` in production or
   `api.sandbox.midtrans.com` in the sandbox.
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
   currency or another amount changes nothing and dispatches
   `PaymentAmountMismatch`. Without a currency, only the amount is
   compared.
4. **Moved forward only.** `pending` → `paid`, `failed`, `expired`;
   `failed` or `expired` → `paid` (a late settlement); `paid` →
   `refunded`. A late `pending` after `paid` is ignored,
   and so is the end of a Xendit invoice other than the one on record.

Order and event identifiers are limited to 255 Unicode characters:
webhooks receive 400 when they exceed this, while application calls to
`Payment.checkout` and `Payment.manager.apply` throw `ArgumentError`
before the gateway or the database is reached. A Midtrans event id holds
the order id, the transaction id and the status, so with Midtrans an
order id stays well under that: Midtrans itself allows 50 characters for
a Snap order id (`transaction_details.order_id`,
https://docs.midtrans.com/reference/json-objects). On MySQL, event ids
that differ only in letter case are one event under the default
collation, while PostgreSQL and SQLite keep them apart.
The JSON log payload is stored intact up to 65,535 UTF-8 bytes; larger
payloads store only `{"truncated":true,"bytes":N}`. The event passed to
application listeners retains its raw payload. No schema migration is needed.

Events are dispatched after the commit, so a listener sees the stored
payment:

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
its listeners should be idempotent.

## Reconciling

A notification can get lost. `dartisan payment:check ORDER-42` asks the
gateway for the payment's status and applies it the same way. With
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
