### Upgrade notes

- Breaking: `Cache.put`, `putMany`, `forever`, `remember` and what else writes to the `database` cache store throw an `ArgumentError` for a key of more than 255 characters, `CACHE_PREFIX` included, as `Cache.add` and `Cache.increment` do: the `key` column holds no more. PostgreSQL, and MySQL in a strict mode, refused such a key with a `QueryException`; SQLite kept it, and MySQL without a strict mode cut it, so that the value was not found again. Shorten the key, or use a hash of it: `Cache.put('page:${sha256.convert(utf8.encode(url))}', page)`, with `package:crypto`.
