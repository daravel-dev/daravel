### Fixed

- `dartisan db:restore` refuses what is not an option (`db:restore backup.sqlite`, `db:restore --to=copy.sqlite 2026-10-29T08:00Z`) and an `--at` that is not a time, with a message and exit code 64. It ignored the first, and restored the newest state over what was meant; the second was an unhandled `FormatException`.
