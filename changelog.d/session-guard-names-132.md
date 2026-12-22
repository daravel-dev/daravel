### Changed

- `daravel_session`: a session guard whose name holds a dot is refused with a `ConfigException` that names it. The session takes a dot in a key for a path, so it kept the user of such a guard in another place than those of the others.

### Upgrade notes

- Breaking: `daravel_session`: an application that registers a session guard with a dot in its name, such as `my.app`, no longer boots. Rename the guard wherever its name stands, also in `.env` and in a Laravel application on the same sessions: the upgrade guide lists the places. Its users log in once more, also with "remember me". Other guards are not concerned.
