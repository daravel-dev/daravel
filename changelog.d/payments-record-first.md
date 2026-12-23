### Added

- `dartisan payment:check --starting` checks every payment that was started over 15 minutes ago and whose gateway's answer is not recorded; `PaymentManager.starting()` lists them, `PaymentRecord.starting` tells one, and `PaymentManager.reconcile` takes a `gateway:`.
- `PaymentPaidTwice`, dispatched when a second payment of one order is paid, and `PaymentEvent.checkoutReference`, with which a gateway of your own takes part in that.
- `PaymentRequest.idempotencyKey`, which `Payment.checkout` sets for the gateway, and `PaymentLookup` with its answer `PaymentFound`, for a gateway of your own that can find a payment it made by the order, open or paid.

### Changed

- `Payment.checkout` for an order that has a `pending` checkout of the same amount, less than a day old, returns that checkout, also when its items, methods or URLs are others; one that comes while the gateway is still asked waits for the answer, up to 40 seconds (80 when that call first searches Xendit for an earlier invoice). It asked the gateway for a second payment before, and then threw `UniqueConstraintViolationException`. For an order that is paid or over, or has another amount, it still throws that, now before the gateway is asked.

- `Payment.find` and `PaymentManager.find` without a gateway prefer, of several payments of one order, one that its gateway answered.

### Fixed

- `Payment.checkout` records the payment before it asks the gateway, and not only after the answer. A process that ended in between, or a gateway that answered too late, left a payment without a record, and its notifications were answered 409. A second attempt for such an order no longer makes a second Stripe session or Xendit invoice; one that finds the Xendit invoice paid records it as paid and is refused, as for any paid order.
- With MySQL's and MariaDB's default collation, which takes `ABC` and `abc` for one id, a notification for order `abc` was applied to order `ABC`, and `Payment.find` gave that one. Order ids are compared exactly now, on every lookup: such a notification is an `unknownOrder` with an error in the log, and `Payment.checkout` for the second of two such orders throws a `DaravelException` that names both, before the gateway is asked (it threw a `UniqueConstraintViolationException` once the gateway had made the payment). Look for such pairs if your order ids are not all of one case.
- A notification about another Stripe session or Xendit invoice of the order than the one on record is no longer taken for that one. `failed` and `expired` change nothing; `paid`, for an order that is not, is recorded with the reference that was paid. When both were paid, the second was answered `unchanged` and nobody heard of it: now `PaymentPaidTwice` is dispatched and an error is logged; it can come more than once for one second payment. Midtrans names a payment differently in both places, so nothing changes there.
- A notification with another amount or currency leaves an error in the log, beside `PaymentAmountMismatch`.
- `dartisan payment:check` no longer ends a payment that began while it judged the attempt before.

### Upgrade notes

- A `Payment.checkout` that throws because the gateway did not answer, or answered with a 5xx, now leaves a `pending` row without a `gateway_reference` in `payment_transactions`. Run `dartisan payment:check --starting` every hour (it needs `...paymentCommands` from `package:daravel_payments/commands.dart` in `bootstrap/commands.dart`): it brings such a payment up to date, or makes it `failed` after 25 hours and dispatches `PaymentFailed`. No migration is needed: what an attempt has to remember is under `_checkout` in the row's `metadata`, which `PaymentRecord.metadata` leaves out from this release on; SQL of your own, and an instance of an earlier release beside this one, sees it with the page's URL.
- When the answer of the gateway cannot be recorded, the log says `Payment started, but the answer of the gateway is not recorded`, with the gateway, the order id and the gateway's reference, and `Payment.checkout` returns the checkout; after 40 seconds it throws a `DaravelException`. In 1.31 the line was `Payment made at the gateway but not recorded`, and the caller got the error of the database: change an alert that looks for the old line.
- `PaymentFound`, `PaymentLookup` and `PaymentPaidTwice` are new names in `package:daravel_payments/daravel_payments.dart`: an application with a class of that name hides one of the two in the import.
