# Vendored: mysql_dart 4.0.1

This directory is the MySQL and MariaDB wire-protocol client of
[mysql_dart](https://pub.dev/packages/mysql_dart) 4.0.1, vendored into
`daravel_mysql` (#758) so fixes can ship with Daravel.

- **Origin:** the mysql_dart 4.0.1 archive on pub.dev. Its `lib/` and
  `test/` are identical to tag `v4.0.1` of
  <https://github.com/insinfo/mysql.dart> (commit `865d9cf`), which was
  also the upstream `main` when this copy was made (2026-12-14).
- **License:** MIT, Copyright (c) 2022-2025 Isaque Neves, and for the
  original work (<https://github.com/zim32/mysql.dart>) BSD, Copyright 2022
  Georgiy Uvarov. The full text is in `../../../THIRD_PARTY_NOTICES.md`
  (`packages/daravel_mysql/THIRD_PARTY_NOTICES.md`).
- **Not public API:** nothing here is exported by `package:daravel_mysql`.

## Layout

Upstream's `lib/` is this directory, path for path
(`lib/src/mysql_client/pool.dart` is `src/mysql_client/pool.dart` here),
and upstream's `test/` is `packages/daravel_mysql/test/wire/`, so an
upstream change applies with its own paths:

```bash
# in a clone of insinfo/mysql.dart, from the Daravel worktree root
git -C <clone> diff v4.0.1 <new-ref> -- lib \
  | git apply -p2 --directory=packages/daravel_mysql/lib/src/wire
git -C <clone> diff v4.0.1 <new-ref> -- test \
  | git apply -p2 --directory=packages/daravel_mysql/test/wire
```

A hunk whose context reaches the imports (rewritten, see below) or a line
changed below does not apply: add `--reject`, and redo what the `.rej`
files hold by hand.

Not vendored: from the pub.dev archive, `example/`, `doc/`, `README.md`,
`CHANGELOG.md`, `AGENTS.md`, `CLAUDE.md`, `SECURITY.md`,
`analysis_options.yaml`, `pubspec.yaml` and `LICENSE` (its text is in
`THIRD_PARTY_NOTICES.md`); the repository's other files (`tool/`,
`scripts/`, `.github/`, `.gitignore`, `.pubignore`); and three files of
`test/` that are not tests (`mysql_client.dart`, `mysql_client_socket.dart`,
`mysql_client_tcp.dart`: an interactive script that asks on stdin before
it drops and recreates a database; upstream's `dart test` does not run
them either, since their names do not end in `_test.dart`).

## Local changes

Every change made to the upstream files, file by file. Nothing else
differs from 4.0.1.

### Every `.dart` file

- A header of seven comment lines: the origin (mysql_dart 4.0.1 and the
  upstream path), the copyright lines, where the licenses and this list
  are, and `// @dart=3.6`.
- `// @dart=3.6` keeps the language version upstream's pubspec declares
  (`sdk: ^3.6.0`), as the code had as a dependency: the same language
  semantics, and `dart format` keeps upstream's formatting (the formatter
  uses the short style below language 3.7), so upstream diffs keep
  applying. Daravel's packages are at language 3.14.
- `package:mysql_dart/...` imports and exports are relative ones in
  `lib/` (`import '../../exception.dart';`) and
  `package:daravel_mysql/src/wire/...` in `test/wire/`.

The fixtures under `test/wire/fixtures/` are JSON and have no header; they
are unchanged.
