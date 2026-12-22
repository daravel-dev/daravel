### Added

- `dartisan doctor --production` notes when `HTTP_CANCEL_ON_TIMEOUT` is not `enforce`; the check does not fail for it (#845).

### Changed

- `dartisan new` writes `HTTP_CANCEL_ON_TIMEOUT=enforce` into the `.env` and `.env.example` of a new project; an existing project keeps `observe` until it is set (#845).
