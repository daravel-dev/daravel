### Added

- `DB.afterCommit(callback)`, Laravel's `DB::afterCommit`: runs the callback once the transaction on the default connection has committed, and at once outside one. It was only on `DB.manager`.

### Upgrade notes

- Breaking: call `Payment.checkout` after the `DB.transaction` that saves the order has returned, or in `DB.afterCommit`. Inside a transaction, on any connection, it now throws a `StateError`, before the gateway is asked and before anything is written. A payment does not roll back with a transaction: its record or its order could be gone while the customer paid. So nothing is recorded after a rollback any more, as 1.31 did for a checkout whose transaction was cancelled or timed out, and the warning in the log that named such a payment is gone. Work that goes on after such a transaction timed out or was cancelled is refused too. A `refreshDatabase` test does not count as a transaction, but a `DB.transaction` of the code under test does.

### Fixed

- A `Payment.checkout` in a `DB.transaction` that was given up, by a cancel (a request past its timeout with `HTTP_CANCEL_ON_TIMEOUT=enforce`) or by the transaction's `timeout`, no longer leaves a payment at the gateway without a record, whose notifications were answered 409 and never applied: such a checkout does not start. See [Payments](docs/guide/payments.md#taking-a-payment).
