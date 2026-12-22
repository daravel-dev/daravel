### Fixed

- `dartisan route:explain --json --output=<path>` sends what the application writes while it boots and shuts down to stderr, as `--json` without a file and as the guide says; it went to stdout (#1004).
- `dartisan route:explain --output=` without a path is a usage error (exit code 64) before the application boots; it booted the application and then failed with a stack trace (#1004).
