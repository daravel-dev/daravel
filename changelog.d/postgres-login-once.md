### Changed

- PostgreSQL: a server that opens its connections again, as after a restart of the database, no longer stands still for it. With Daravel's own client each login by SCRAM-SHA-256, the default of PostgreSQL, was 20 ms of hashing in which the isolate answered nothing; what comes of a password and the salt of its user is now worked out once and kept, as RFC 5802 allows. Measured with 10 connections opened at once: 200 ms of work became 20, and the longest pause of 120 ms became 2; with 48 connections 950 ms became 120, and 750 ms became 16.
