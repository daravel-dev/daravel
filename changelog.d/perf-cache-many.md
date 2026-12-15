### Changed

- The database cache store batches `many` reads in groups of up to 50 distinct keys and removes expired entries with a guarded delete per batch.
