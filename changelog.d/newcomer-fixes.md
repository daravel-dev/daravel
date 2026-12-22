### Changed

- `make:policy --model` (and `make:model --policy`/`--all`) writes a policy that refuses every ability until you decide, like Laravel's stub. It used to let everyone, guests included, `viewAny` and `view`, and every logged-in user `create`.

### Upgrade notes

- A policy that `make:policy --model` writes from now on answers `false` for `viewAny`, `view` and `create` too: open the abilities you want. The policies you have, and a stub you published with `stub:publish`, do not change; look through policies generated earlier for a `create` that still says `user != null`.
