### Fixed

- A dispatch of a debounced job replaces the ones before it only once it is on the queue itself. Before, it did so first: when its push then failed, when the cache store went down in the middle of it, or when the process ended there, an older one that a worker met meanwhile was dropped and neither ran. The same for a push with `afterCommit: false` in a transaction that rolls back. Now the older one runs. A dispatch no longer throws when the store fails after its job was queued: that is logged, and the older ones may run too.
