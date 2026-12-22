### Fixed

- With `DB.whenQueryingForLongerThan`, a query of work that outlives its request, job or command no longer throws a `StateError` after it ran. The time of such work is counted for itself (#845).
