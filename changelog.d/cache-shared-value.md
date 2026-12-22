### Fixed

- `Cache.remember` and `rememberForever` gave the callers of an isolate that missed a key together the same object, so what one request added to a cached list was in the answer of another one. On a store that keeps JSON (`redis`, `file`, `database`, `process` for a JSON-shaped value) and on `tiered`, each caller that waited, for `flexible` too, gets a copy of its own now, with the types the callback gave, also while the store is gone. The `memory` store, and `process` within one isolate for any other value, still give every caller the object they keep, as their reads do.
- `Cache.remember` and `rememberForever` inside `DB.transaction` compute a missing value for themselves, as `flexible` does, instead of waiting for another caller or its lock. On SQLite, or with a full pool, the two could wait for each other until both failed. And with `HTTP_CANCEL_ON_TIMEOUT=enforce`, a request cancelled in its transaction failed the others that waited for its value.

### Upgrade notes

- A caller of `Cache.remember`, `rememberForever` or `flexible` that waited for the computation of another no longer gets the identical object, except where the store hands out the object it keeps; a value of a class of your own is copied as between isolates, and a model in the copy uses the application's `DatabaseManager`, also when it was loaded through another one. The copies cost time when many callers wait for a large value: 100 callers for 1 MB of rows are served within 1.2 seconds, less than half the time of 100 reads of it.
- Breaking: callers of `Cache.remember` or `rememberForever` that are inside `DB.transaction` run the callback once each when they miss a key at the same moment. Ask for an expensive value before the transaction.
