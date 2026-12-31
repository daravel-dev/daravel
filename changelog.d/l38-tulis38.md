### Changed

- Models: a write costs the framework less. A validated POST that creates one row takes about 8 % fewer instructions on PostgreSQL and on MySQL, a PUT that reads a row and changes it about 10 % fewer on PostgreSQL and 12 % on MySQL: a save asks fewer times what has changed when nobody listens to its events, compares texts, numbers and dates as such, and copies its values fewer times on their way to the statement. The order of the events, what a listener sees, transactions and `afterCommit` are as they were.
- Models: a read costs the framework less. One row by its key with one relation takes about 8 % fewer instructions on PostgreSQL and 11 % on MySQL, a page of 50 with their relation about 6 % and 4 %: a read and the load of a relation wait for their statement and for nothing else, PostgreSQL's timestamps of the same day as the one before take its year, month and day from there, its numbers of eight bytes are read in fewer steps, the address of a page is put together once for an answer, and MySQL's description of a result, sent again with each, is compared eight bytes at a time.

### Fixed

- Models: `save()` of a model that was read without its key, and that had nothing to write when it was called, succeeds without writing also when a value is set before it has ended: that value stays to be saved. It threw a `MissingAttributeException`. With something to write at the call it throws as before, and so it does for what a listener of that save sets.
