### Fixed

- `dartisan pub:add`, `redis:install` and `db:install` in a project on a local checkout (`dartisan new --path` or `--path-deps`) also write the package, and the packages of the checkout it needs, under `dependency_overrides`. Before, `pub:add redis` after `pub:add session` ended in "version solving failed", because `daravel_redis` names `daravel_session` by version.
