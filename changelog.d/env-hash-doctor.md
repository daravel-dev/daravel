### Added

- `dartisan doctor` names the keys of the plain `.env` files, never their values, whose value Laravel reads shorter: without quotes Laravel ends a value at any `#` (`KEY=ab#cd` is `ab`), Daravel only at one behind a blank. `Env.keysCutByLaravel` gives the same list.
