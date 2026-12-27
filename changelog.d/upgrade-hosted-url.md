### Fixed

- `dartisan upgrade` asks the server in `PUB_HOSTED_URL` for versions, as `dart pub` does; it always asked pub.dev, so that behind a mirror it could not reach pub.dev, or chose a version that the mirror does not have.
