### Upgrade notes

- On MySQL and MariaDB a `TINYINT(1)` reads as the number it holds, as in Laravel, and no longer as 0 or 1. This changes something only where such a column holds other numbers than these two. Code that asks such a column `== 1` for any number but 0 should give it the `boolean` cast, which is true for those.

### Fixed

- MySQL and MariaDB: a `TINYINT(1)` that an application counts in, such as a status of 0, 1 or 2, was read as 1 for any number above 0 and as 0 for one below, in queries, models and their JSON. `dartisan db:transfer` copied what it had read, so a 2 arrived as a 1. It is read as the number it is, as in Laravel. The `boolean` cast is true for any number but 0, as before for those above it.
