### Fixed

- A guard whose `resolveUser` throws has no answer for the request: whoever asks it again asks anew, also when a guard of the same name that it wraps had found a user before the failure. A user set beside it with `setUser` stays.
