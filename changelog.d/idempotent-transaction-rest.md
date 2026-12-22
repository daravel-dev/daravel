### Fixed

- An `.idempotent()` route inside a `DB.transaction` that a middleware opened around it: a key whose lock is lost before the commit is in the log; with the `database` store the key also stays taken while the answer cannot be stored after the commit; and with `attempts:`, a second try that fails before the handler is not kept as the answer.
