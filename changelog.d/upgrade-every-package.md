### Fixed

- `dartisan upgrade` sets the constraints of every package Daravel releases: `daravel_session`, `daravel_horizon`, `daravel_reverb`, `daravel_reverb_client`, `daravel_mcp` and `daravel_lints_plugin` kept the version they had, so `dart pub upgrade` could not resolve the new core next to them. A test keeps `daravelPackages` equal to the published packages of the workspace.

### Upgrade notes

- If you upgraded with `dartisan upgrade` from 1.29.0-rc.3 or earlier, check the constraints of the six packages above in `pubspec.yaml`; this version sets them.
