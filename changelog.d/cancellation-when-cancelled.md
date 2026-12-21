### Added

- `CancellationToken.whenCancelled`: a future that completes when the token is cancelled, or at once for a token that is already cancelled. Every caller gets the same future, and a token that nobody waits on allocates nothing.
- `CancellationToken.onCancel(callback)` calls `callback` once when the token is cancelled, in the zone it was added in. Listeners are called in the order they were added. One that throws reports its error to its own zone, and the others are still called. Once called, the token releases them. It returns a `CancellationListener`: `remove()` makes the token forget the callback when the wait ends first, so a wait repeated over the life of a token holds nothing. On a token that is already cancelled, the callback runs in a microtask.
