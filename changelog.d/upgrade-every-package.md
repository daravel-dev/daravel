### Fixed

- `dartisan upgrade` sets the constraints of every package Daravel releases: `daravel_session`, `daravel_horizon`, `daravel_reverb`, `daravel_reverb_client`, `daravel_mcp` and `daravel_lints_plugin` were left as they were, which could keep an upgrade from resolving when their constraint did not allow the new version. A test keeps `daravelPackages` equal to the published packages of the workspace.
- `dartisan upgrade` reads `pubspec.yaml` as YAML and replaces only the text of each constraint: a Daravel package given as an inline map with `path:` or `git:` (`daravel_session: {path: ../session}`) or through an alias is left alone instead of becoming a hosted constraint, a `version:` is found in an inline map or one over several lines, quoted names and constraints (also one over two lines) are read, and comments and the file's line endings are kept. A `pubspec.yaml` that is not valid YAML is left as it is.

### Upgrade notes

- If you upgraded with `dartisan upgrade` from 1.29.0-rc.3 or earlier, check the constraints of the six packages above in `pubspec.yaml` (`dependencies` and `dev_dependencies`); `dartisan upgrade` sets them now. It does not edit `analysis_options.yaml`: where `daravel_lints_plugin` is named there with a version, set it yourself.
