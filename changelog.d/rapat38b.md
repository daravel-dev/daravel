### Fixed

- `dartisan migrate:rollback` and `migrate:reset` leave an empty table on the connection of a setting (`SESSION_CONNECTION`) where the `migrations` of that other database hold the same migration: another application has made the table there and would not make it again.
- `Http`: a download with `sinkToFile` that failed, on a full disk say, could end with an error about the file it had left in place of its own, and the file stayed.
- `daravel_mysql`: a connection that rests in the pool no longer keeps what the last request on it held in memory, when its statement had a time limit.
