### Added

- `dartisan new --path-deps` writes `path:` dependencies on the packages of the Daravel checkout that `dartisan` runs from (`daravel`, `daravel_mysql`, `dartisan_cli`, `daravel_test`, and `daravel_lints` among the overrides), as `--path=<checkout>` does for a checkout named by hand; from a release, or from a git dependency's commit in the pub cache, it stops with exit code 1 and says why. `daravelCheckoutOf` and `dartisanCheckout()` in `package:dartisan_cli` tell a repository from a release: the running `dartisan_cli` package is a repository's when it is the `packages/dartisan_cli` of a directory that also has `packages/daravel`, and a compiled `dartisan`, which has no package directory, when it lies inside such a directory (#483).

### Changed

- `dartisan new` run from a source checkout of Daravel (`dart run packages/dartisan_cli/bin/dartisan.dart`, `dart pub global activate --source path`, or an executable compiled inside a clone) without `--path-deps`, `--path` or `--source` no longer writes `^<version>` constraints on the packages on pub.dev, whose published version can lack APIs that the checkout's templates use, so the project might not compile: it writes nothing, names the options, and exits with code 1. A `dartisan_cli` that a git dependency put in the pub cache (`<cache>/git/<name>-<commit>`) is not a source checkout, but it stops the same way and names `--source=git --ref=<commit>` with its own commit instead of `--path-deps`. `--source=pub` writes the pub.dev constraints anyway. The `dartisan` from pub.dev (`dart pub global activate dartisan_cli`, or `dart run dartisan_cli:dartisan` in a project on pub.dev) is unaffected (#483).

### Upgrade notes

- `dartisan new` from a source checkout or a git dependency without `--path-deps`, `--path` or `--source` exits with code 1 instead of creating a project; a script that runs it so needs one of them (`--source=pub` keeps the pub.dev constraints). New public names in `package:dartisan_cli`: `daravelCheckoutOf`, `dartisanCheckout` and the `checkout` parameter of `NewCommand`, which is for tests (#483).
- `db:install` and `redis:install` in a project on a local checkout add a `path:` dependency instead of `^<version>`, as the note under Fixed says (#483).

### Fixed

- `db:install`, `redis:install`, and `pub:add` of `sqlite`, `postgres`, `mysql` or `redis` (which runs them), in a project that takes `daravel` from a local checkout (`path:`), took the package from pub.dev (`^<version>`), though the dartisan guide says such a project gets the package from the same checkout; they now add it as a `path:` dependency on that checkout, as `pub:add` already did for the other first-party packages (#483).
