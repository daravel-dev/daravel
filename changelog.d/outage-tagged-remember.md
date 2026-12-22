### Fixed

- `Cache.tags([...]).remember`, `rememberForever` and `flexible` shared no computation between the callers of an isolate, since `Cache.tags` makes a repository at every call: while Redis was down each request of a burst computed for itself. They compute once at a time per isolate and key now, as without tags.
