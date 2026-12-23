### Changed

- `dartisan upgrade` while a release is still being published says to try again later. It no longer suggests `dart pub upgrade daravel`, which moves the core alone.

### Upgrade notes

- Coming from 1.29.2 or older, upgrade `daravel_mysql` together with `daravel` (also when you do not use MySQL: `dartisan_cli` needs it): `dart pub upgrade daravel daravel_mysql`. `daravel_mysql` 1.29.2 and older do not compile beside `daravel` 1.30 or later. `dartisan upgrade` moves both.
