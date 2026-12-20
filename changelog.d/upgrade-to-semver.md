### Fixed

- `dartisan upgrade --to=<version>` checks the version as pub parses it (`Version.parse` of `package:pub_semver`) instead of a regular expression that disagreed with semver both ways: build metadata (`1.29.0+build`) and a hyphen inside a pre-release identifier (`1.29.0-beta-1`) were refused with exit 64, while an underscore or an empty identifier in a pre-release (`1.29.0-rc_1`, `1.29.0-rc..1`, `1.29.0-rc.`) was accepted, by `--check` and, without it, all the way to the pub.dev lookup and the pubspec. Release candidates such as `1.29.0-rc.3` are accepted as before (#830).
