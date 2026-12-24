### Fixed

- `file` cache store and `file` session driver: `replace` and `forget` (`remove`) of one key come one after the other, in all isolates and processes of the machine, as in the other stores.
- `file` cache store: a write that fails (a full disk) is an error for every request whose write of that key waited for it. Those requests got no answer from the store.
- `file` cache store: where the system refuses file locks (a security profile, a share without them), `add`, `increment`, `decrement`, `touch` and `Cache.lock` say so at once, not after 30 seconds; `replace` and `forget`, and the sessions of the `file` driver, go on without one.

### Upgrade notes

- The `file` session driver keeps one lock file for all sessions, `.daravel-remove.lock` in its directory, on Linux too, and the `file` cache store `mutex/forget.lock`. Run the processes that share such a directory as the same user: one that cannot use the file takes turns only within each isolate, and logs a warning once that names the file and what to do.
