### Fixed

- An error that the body of a transaction throws after the transaction was given up, at the `timeout` of `DB.transaction` or by a cancel, is logged. It was dropped before (#845).
