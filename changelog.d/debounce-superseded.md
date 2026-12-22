### Fixed

- A debounced job that a newer dispatch replaced no longer runs after the newest one: when it had a longer delay of its own, or was waiting for another try, it ran once the cache store had forgotten the newest one, five minutes later at the earliest. That is now remembered until an hour after the last older dispatch fell due.
