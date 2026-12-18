### Fixed

- `dartisan upgrade` sets the constraints of every package Daravel releases: `daravel_session`, `daravel_horizon`, `daravel_reverb`, `daravel_reverb_client`, `daravel_mcp` and `daravel_lints_plugin` were left as they were, which could keep an upgrade from resolving when their constraint did not allow the new version. A test keeps `daravelPackages` equal to the published packages of the workspace.
- `dartisan upgrade` leaves a Daravel package given as an inline map with `path:` or `git:` (`daravel_session: {path: ../session}`) alone, as it did the same map over several lines, instead of making it a hosted constraint; an inline `{version: ...}` gets the new constraint, and a comment after the package name no longer counts as its constraint.

### Upgrade notes

- If you upgraded with `dartisan upgrade` from 1.29.0-rc.3 or earlier, check the constraints of the six packages above in `pubspec.yaml` (`dependencies` and `dev_dependencies`); `dartisan upgrade` sets them now. It does not edit `analysis_options.yaml`: where `daravel_lints_plugin` is named there with a version, set it yourself.
