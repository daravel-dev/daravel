### Changed

- JWT denylist with `CACHE_STORE=database`: a row that holds no value of the store counts as a revocation, as a damaged file of the `file` store does. The token gets a `401`.
