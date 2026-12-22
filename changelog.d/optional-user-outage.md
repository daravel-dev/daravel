### Added

- `AuthManager.optionalUser({guard})`: the user, for code that also runs where there is nobody to ask. It is null for a guest, without a guard of that name and outside a request; an error of the guard (its store is down) goes on to the caller, so that a user who cannot be read is not taken for a guest.

### Upgrade notes

- While a user cannot be read (the store of the JWT denylist, or the database of the guard, is down), `Feature.active`, `Feature.activate`, the `feature:` middleware and the other calls without `forScope` throw the guard's error (503 for a JWT) where they went on with the flags of a guest. Requests without a token go on.
- New public names: `AuthManager.optionalUser`.

### Fixed

- Feature flags took a user who could not be read for a guest. `Feature.activate('new-checkout')` by one user while Redis was down stored the flag for the scope that all guests share, and with `PENNANT_STORE=database` it stayed there after Redis was back.
