### Fixed

- `dartisan route:explain --json --output=<path>` sends what the application writes while it boots and shuts down to stderr, as `--json` without a file and as the guide says; it went to stdout (#1004).
