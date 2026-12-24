### Fixed

- `file` cache store and `file` session driver: `replace` and `forget` (`remove`) of one key come one after the other, in all isolates and processes of the machine, as in the other stores.
- `file` cache store: a write that fails (a full disk) is an error for every request whose write of that key waited for it. Those requests got no answer from the store.

### Upgrade notes

- The `file` session driver keeps one lock file for all sessions, `.daravel-remove.lock` in its directory, on Linux too, and the `file` cache store `mutex/forget.lock`. Run the processes that share such a directory as the same user: one that cannot open the file takes turns only with itself.
