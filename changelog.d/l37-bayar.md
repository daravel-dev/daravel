### Upgrade notes

- `daravel_payments`: `toMinorUnits` and `fromMinorUnits` count Uganda's shilling (UGX) in hundredths and BHD, JOD, KWD, OMR and TND in thousandths, as Stripe does, and `UGX` is no longer in `zeroDecimalCurrencies`. A Stripe checkout in one of these six that was started before the upgrade and is paid after it asked the customer for too little: its notification is an `amountMismatch`, where the order was marked paid.

### Fixed

- `daravel_payments`: with Stripe, a payment in Ugandan shillings charged a hundredth of its amount, and one in BHD, JOD, KWD, OMR or TND a tenth, and the order was marked paid, since the notification was read with the same wrong factor.
