### Fixed

- SQLite: a script of `DB.unprepared` that begins a transaction (`BEGIN; INSERT ...; COMMIT`) and fails before its `COMMIT` no longer leaves that transaction open on the one connection that all requests of the isolate share. What other requests wrote next was told to them as saved, but was part of it, held the write lock of the file, and was gone with the next `ROLLBACK` or restart. It is rolled back now before the error is told. A transaction that was open before the script stays open.
