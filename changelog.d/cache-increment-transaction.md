### Fixed

- `Cache.increment` on the database store inside a MySQL transaction no longer fails with "kept losing races" when another connection changed the counter after the transaction's first read; it counts on from the committed value. MariaDB 11.6 and later refuse such a write themselves (error 1020), as before.
