### Fixed

- `dartisan cache:prune-stale-tags` finds the tag lists with `COMPAT_LARAVEL_VERSION=10`, whose keys have a `:` after `CACHE_PREFIX`; it said `0 tag lists` and pruned nothing.
