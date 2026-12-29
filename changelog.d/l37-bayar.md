### Upgrade notes

- `daravel_payments`: `toMinorUnits` and `fromMinorUnits` count Uganda's shilling (UGX) in hundredths and BHD, JOD, KWD, OMR and TND in thousandths, as Stripe does, and `UGX` is no longer in `zeroDecimalCurrencies`. A Stripe checkout in one of these six that was started before the upgrade and is paid after it asked the customer for too little: its notification is an `amountMismatch`, where the order was marked paid.
- `daravel_payments`: `Payment.checkout` with Stripe throws an `ArgumentError` when the `items` do not add up to the `amount`. Give a shipping cost, a tax or a rounding a line of its own, or leave `items` out.

### Fixed

- `daravel_payments`: with Stripe, a payment in Ugandan shillings charged a hundredth of its amount, and one in BHD, JOD, KWD, OMR or TND a tenth, and the order was marked paid, since the notification was read with the same wrong factor.
- `daravel_payments`: a Stripe checkout whose `items` did not add up to its `amount` charged the sum of the items, and the paid order stayed `pending` as an `amountMismatch`. It is refused before Stripe is asked.
- `daravel_payments`: a Stripe order that costs nothing stayed `pending` when its session was completed, since the notification says `no_payment_required` instead of `paid`; `dartisan payment:check` made it `paid`, and now the notification does.
- `daravel_payments`: a Stripe event about something else than a checkout (`customer.created`, `payout.paid`) was answered 409 as an `unknownOrder`, so Stripe sent it again for three days and showed the endpoint as failing. It is `ignored`, with a 200, as is every notification that says nothing about the status of a payment.
- `daravel_payments`: `paid_at` of a Stripe payment is when Stripe says it was paid (`created` of the event), and no longer when the notification arrived, which is up to three days later when the application was down.
- `daravel_payments`: a Midtrans item name longer than 50 characters whose 50th was an emoji was sent with half of that character.
- `daravel_payments`: `dartisan payment:check` ended with an `Invalid argument(s)` for a Stripe order whose checkout was given up after a day without an answer; it says `unchanged`.
