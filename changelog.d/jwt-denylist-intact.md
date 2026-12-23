### Changed

- JWT denylist with `CACHE_STORE=database`: a row whose `value` cannot be read counts as a revocation, as a damaged file of the `file` store does. The token gets a `401`.
