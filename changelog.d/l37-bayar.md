### Upgrade notes

- `daravel_payments`: `toMinorUnits` and `fromMinorUnits` count Uganda's shilling (UGX) in hundredths and BHD, JOD, KWD, OMR and TND in thousandths, as Stripe does, and `UGX` is no longer in `zeroDecimalCurrencies`. A Stripe checkout in one of these six that was started before the upgrade and is paid after it asked the customer for too little: its notification is an `amountMismatch`, where the order was marked paid.
- `daravel_payments`: `Payment.checkout` with Stripe throws an `ArgumentError` when the `items` do not add up to the `amount`. Give a shipping cost, a tax or a rounding a line of its own, or leave `items` out.
- `daravel_livekit`: an event whose route answered with an error reaches the handler again when LiveKit sends it again. A handler that had done half of its work before it failed does that half twice, unless it checks.
- `daravel_payments`: `payment_type` of a Stripe payment is null when the session takes more than one payment method, where it was the first of them. The PaymentIntent has the one that was used.
- `daravel_payments`: `Payment.checkout` with Stripe throws an `ArgumentError` for a fraction of a shilling (UGX) or a króna (ISK), in the `amount` or the price of an item. Stripe charges whole ones only.

### Fixed

- `daravel_payments`: with Stripe, a payment in Ugandan shillings charged a hundredth of its amount, and one in BHD, JOD, KWD, OMR or TND a tenth, and the order was marked paid, since the notification was read with the same wrong factor.
- `daravel_payments`: a Stripe checkout whose `items` did not add up to its `amount` charged the sum of the items, and the paid order stayed `pending` as an `amountMismatch`. It is refused before Stripe is asked.
- `daravel_payments`: a Stripe order that costs nothing stayed `pending` when its session was completed, since the notification says `no_payment_required` instead of `paid`; `dartisan payment:check` made it `paid`, and now the notification does.
- `daravel_payments`: a Stripe event about something else than a checkout (`customer.created`, `payout.paid`) was answered 409 as an `unknownOrder`, so Stripe sent it again for three days and showed the endpoint as failing. It is `ignored`, with a 200, as is every notification that says nothing about the status of a payment.
- `daravel_payments`: `paid_at` of a Stripe payment is when Stripe says it was paid (`created` of the event), and no longer when the notification arrived, which is up to three days later when the application was down.
- `daravel_payments`: a Midtrans item name longer than 50 characters whose 50th was an emoji was sent with half of that character.
- `daravel_payments`: `dartisan payment:check` ended with an `Invalid argument(s)` for a Stripe order whose checkout was given up after a day without an answer; it says `unchanged`.
- `daravel_livekit`: an event whose handler failed was lost. LiveKit sends one again that it got a 5xx for, and `Livekit.webhook` refused it as already received (401), so a `room_finished` that met a database that was down for a moment never came through. The id is forgotten when the request is answered with an error.
- `daravel_google`: guests read from an event and sent back (`patch` with `[...event.attendees!, newGuest]`) lost their answers: `EventAttendee.toJson` left the `responseStatus` out, and Google set everybody back to `needsAction`.
- `daravel_google`: one guest without an `email` in Google's answer, which gives it "if available", ended the whole `GoogleCalendar.list` (and `get`) with a null check error. Such a guest has an empty `email`.
- `daravel_google`, `daravel_livekit`: a setting that is there without a value counts as not set. `GOOGLE_CALENDAR_IMPERSONATE=` asked Google for a token for nobody and was refused, `GOOGLE_CALENDAR_ID=` called a calendar without an id instead of `primary`, and `LIVEKIT_URL=` or `LIVEKIT_API_SECRET=` hid `LIVEKIT_HOST` or `LIVEKIT_SECRET_KEY`.
- `daravel_payments`: an amount worked out with doubles, such as `100000 * 1.11` (`111000.00000000001`), is the whole amount it stands for. Midtrans' gateway refused it with `Midtrans takes whole rupiah`, and Xendit was sent all its digits.
- `daravel_payments`: a Stripe payment by bank debit was recorded with `payment_type` `card` when the session took both: a session names the methods it accepts, not the one that was used. With one method that is the one; with several, `payment_type` is null.
- `daravel_google`: `GoogleCalendar.patch` moves an all-day event to a time of day, and back. Google merges a patch into the `start` and `end` it has, so the event got a `date` and a `dateTime` and was refused.
- `daravel_google`: `Google.oauth.revoke(token)` threw a `GoogleException` for a token that had expired or that the user had revoked in their Google account, so an application's "Disconnect" ended in a 500 and the user stayed connected there. Such a token is taken as revoked.
- `daravel_payments`: a Stripe session with an amount that says `no_payment_required` does not make its order paid, neither by its notification nor by `dartisan payment:check`, which took it as paid until now. Only one that costs nothing is paid that way.
