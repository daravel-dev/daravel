### Fixed

- `daravel_permission`: a permission change is seen by every server although the cache was cleared. The version the servers share is a random number now, not a count, and gets a new value when it is missing from the cache store. A change made while the store cannot be reached still throws the store's error, but the other isolates of the server hear of it at once, and the other servers once the store is back. Servers of an earlier release can run beside this one during a rolling deploy.
