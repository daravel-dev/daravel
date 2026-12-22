### Upgrade notes

- `daravel_permission`: while the cache store cannot be reached, a role or permission change inside `DB.transaction` is committed, and `DB.transaction` then throws the store's error. In 1.29.2 the error came inside the transaction and rolled it back.

### Fixed

- `daravel_permission`: a permission change is seen by every server although the cache was cleared. The version the servers share is a random number now, not a count, and gets a new value when it is missing from the cache store. A change made while the store cannot be reached still throws the store's error, but the other isolates of the server hear of it at once, and the other servers once the store is back. Servers of 1.29.2 or earlier can run beside this one during a rolling deploy.
- `daravel_permission`: a permission change made inside `DB.transaction` is announced to the other isolates and servers once the transaction commits, and not when it rolls back. Checks inside a transaction read the database, not the cache, so that a change that is rolled back is never kept.
