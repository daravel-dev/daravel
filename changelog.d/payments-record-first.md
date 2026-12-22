### Added

- `dartisan payment:check --starting` checks every payment that was started over 15 minutes ago and whose gateway's answer is not recorded; `PaymentManager.starting()` lists them, `PaymentRecord.starting` tells one, and `PaymentManager.reconcile` takes a `gateway:`.
- `PaymentRequest.idempotencyKey`, which `Payment.checkout` sets for the gateway, and `PaymentLookup`, for a gateway of your own that can find a payment it made by the order.

### Changed

- `Payment.checkout` for an order that has a `pending` checkout of the same amount, less than a day old, returns that checkout, also when its items, methods or URLs are others; one that comes while the gateway is still asked waits for the answer, up to 40 seconds (80 when that call first searches Xendit for an earlier invoice), or throws at once inside a transaction. It asked the gateway for a second payment before, and then threw `UniqueConstraintViolationException`. For an order that is paid or over, or has another amount, it still throws that, now before the gateway is asked.

- `Payment.find` and `PaymentManager.find` without a gateway prefer, of several payments of one order, one that its gateway answered.

### Fixed

- `Payment.checkout` records the payment before it asks the gateway, and not only after the answer. A process that ended in between, or a gateway that answered too late, left a payment without a record, and its notifications were answered 409. A second attempt for such an order no longer makes a second Stripe session or Xendit invoice.
- An `EXPIRED` callback of a Xendit invoice that is not the one on record no longer makes the payment `expired`: the customer may still have the page of the other. The same goes for `failed`, and for every gateway that is a `PaymentLookup`.

### Upgrade notes

- A `Payment.checkout` that throws because the gateway did not answer, or answered with a 5xx, now leaves a `pending` row without a `gateway_reference` in `payment_transactions`. Run `dartisan payment:check --starting` every hour: it brings such a payment up to date, or makes it `failed` after 25 hours and dispatches `PaymentFailed`. No migration is needed: what an attempt has to remember is under `_checkout` in the row's `metadata`, which `PaymentRecord.metadata` leaves out from this release on; SQL of your own, and an instance of an earlier release beside this one, sees it with the page's URL.
- `PaymentLookup` is a new name in `package:daravel_payments/daravel_payments.dart`: an application with a class of that name hides one of the two in the import.
