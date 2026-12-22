### Changed

- The guide says what holds since 1.30.0: a plain `SELECT` keeps a `VECTOR` column of MariaDB, whose bytes `Cast.vector` and `hybrid(rerank: true)` of daravel_scout read. In 1.29 and earlier the bytes were lost, so `selectVector` was needed, and `hybrid(rerank: true)` failed with a `FormatException` there.
