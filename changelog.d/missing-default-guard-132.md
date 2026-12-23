### Added

- `dartisan doctor` warns when the default guard (`AUTH_GUARD`, `token` when unset) is not one that `withAuth` registers, and the application logs it once each time it boots (the server, not each of its HTTP isolates, and a `dartisan` command), outside `APP_ENV=testing`. Until now nothing said why every gate and dashboard answered a signed-in user with 403. `doctor --production` prints it as a note, so a container that starts with that gate still starts.

### Fixed

- An application without its default guard threw and caught an error for every throttled request and every gate it asked; it no longer does.
