### Added

- `dartisan profile <METHOD> <path>` says where the time of one route goes: it runs the application in a process of its own, asks the route 200 times (`--times`) and shows the median answer, how much of it was CPU and how much waiting, the queries of one request with the same one many times named (and the relation to eager load), the functions of the application with the most CPU with file and line, and the shares of Daravel, the database client and JSON. An answer of another kind than the first (a `500` after a `200`) is counted on top and makes the exit code 1. A route that writes is rolled back each time and refused outside `APP_ENV=local` and `testing` without `--force`; `--as=<user id>`, `--header`, `--json-body` and `--json` (#448). Laravel has no such command.

### Upgrade notes

- `package:dartisan_cli` exports a new name, `ProfileCommand`, and `dartisan` has a new command `profile`: give a command of your own with that name (`bootstrap/commands.dart`) another one before you upgrade. With two of one name no `dartisan` command runs: each ends with `Duplicate command "profile"`.
