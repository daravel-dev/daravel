### Fixed

- `dartisan upgrade` sets the constraints of every package Daravel releases: `daravel_session`, `daravel_horizon`, `daravel_reverb`, `daravel_reverb_client`, `daravel_mcp` and `daravel_lints_plugin` were left as they were, which could keep an upgrade from resolving when their constraint did not allow the new version. A test keeps `daravelPackages` equal to the published packages of the workspace.
- `dartisan upgrade` reads `pubspec.yaml` as YAML and replaces only the text of each constraint: a Daravel package given as an inline map with `path:` or `git:` (`daravel_session: {path: ../session}`) is left alone instead of becoming a hosted constraint, a `version:` is found in an inline map or one over several lines, quoted names and constraints (also one over two lines) are read, and comments, a byte order mark and the file's line endings are kept. What it cannot change safely it names and leaves alone: a constraint or section shared through an anchor and an alias, and a block scalar (`>-`). A package without a constraint keeps none, and a `pubspec.yaml` that is not valid YAML is left as it is; if `dart pub upgrade` fails, the file's bytes are put back.

### Upgrade notes

- If you upgraded with `dartisan upgrade` from 1.29.0-rc.3 or earlier, check the constraints of the six packages above in `pubspec.yaml` (`dependencies` and `dev_dependencies`); `dartisan upgrade` sets them now. It does not edit `analysis_options.yaml`: where `daravel_lints_plugin` is named there with a version, set it yourself.
