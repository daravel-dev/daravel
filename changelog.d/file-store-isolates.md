### Fixed

- The `file` cache store (`CACHE_STORE=file`, `CACHE_LIMITER=file`): `add`, `increment`, `decrement` and `touch` are one step across the isolates of a server as well as across processes, so a count, a key that is added once and a rate limit are exact whatever `APP_ISOLATES` is. It needs no setting and no coordinator: a queue worker and a `dartisan` command that share the directory take part. An isolate or a process that dies leaves no lock behind.
- The `file` cache store: a read that finds an expired entry leaves the one that an `add` or an `increment` has written meanwhile.

### Upgrade notes

- The callers of one key of the `file` cache store take turns across the isolates of a server. A turn costs less than a millisecond, handing it to another isolate or process one or two more; a key that every request counts is faster with `CACHE_LIMITER` unset (the coordinator counts) or on Redis. Restart the processes that share the directory (servers, queue workers) together: one of an earlier version can wait long for a key that the new ones keep busy.
