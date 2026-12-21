### Added

- `doctor` warns when the `daravel` server of `.mcp.json` starts with a shell of one operating system (`powershell`, `bash`, ...), with `dart run`, or with a Dart script the project does not have, and names `dartisan mcp:install --force` as the fix; `doctor --production` leaves it out (#578).

### Upgrade notes

- `mcpConfigCheck` is a new public name of `package:dartisan_cli/dartisan_cli.dart`: a file that imports another library with that name has to hide one of the two.
