### Fixed

- `dartisan upgrade` keeps an exact pin exact: a constraint that pub reads as one version (`daravel: 1.28.2`, also `>=1.28.2 <=1.28.2`) becomes `daravel: 1.29.0`, not `^1.29.0`, so a project that keeps `pubspec.lock` out of git still deploys the version it tested; a caret or a range still becomes `^<version>`, the output names the pinned packages apart, and what it cannot change (git, a path, an alias, a block scalar) is still left as it is and named (#829).
- `dartisan upgrade` writes a quoted constraint back inside its quotes, so text right after the closing quote (`"1.28.2"#pin`) no longer becomes part of the version.
