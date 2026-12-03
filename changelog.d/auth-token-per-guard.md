### Changed

- `AuthManager.register`, and so `auth.token`, `auth.jwt`, `auth.viaRequest` and `auth.session` in `withAuth`, throws a `ConfigException` for a guard whose `name` is not the name it is registered as (naming the guard and both names), and for a guard whose `name` is that of a guard registered already (naming both guards): the request keeps the user and the token of each guard under the guard's name, so two guards of one name would share them, and one guard's `revokeCurrent` could delete a row of the other guard's table. Daravel 1.27.12 logged a warning for both and kept them. Registering the same guard object again changes nothing. The `onWarning` parameter of the `AuthManager` constructor, which carried those warnings, is deprecated and never called.

### Upgrade notes

- A guard is registered under its own `name`, and one guard to a name: an application that calls `register` with a name other than the guard's `name`, or registers a second guard under a name already taken, no longer boots (`ConfigException`). `auth.token`, `auth.jwt`, `auth.viaRequest` and `auth.session` give the guard the name they register it as, so only two registrations of one name, or a hand-written `register(key, guard)` whose `key` is not `guard.name`, are refused: give each guard a name of its own, and register it under that name.
