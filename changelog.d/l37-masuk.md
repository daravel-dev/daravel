### Fixed

- `Auth.once` and `Auth.onceUsingId` set the user on the guard that was the active one when they were called, also when `Auth.useForRequest` chooses another before the user is found.
