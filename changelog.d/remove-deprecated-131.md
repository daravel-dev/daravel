### Added

- `daravel` and `dartisan_cli` ship data for `dart fix` (`lib/fix_data.yaml`): `dart fix --apply` in an application drops the `onWarning:` argument of `AuthManager` and renames `mcpRefusedCommands` (#843).
- `dartisan upgrade` to 1.31 or later names the Dart files of the project that use an API or a command 1.31 removed, with what to do about each; it does not read other files, such as a CI workflow. The notes are those of the `dartisan` that runs: run `dartisan self-update` first, since a `dartisan` of 1.30 does not know them (#842, #843).

### Changed

- `canonical` of `package:dartisan_cli`, a helper of the removed `daragic:export`, is deprecated: copy it when you need it (#843).

### Upgrade notes

- Breaking: `dartisan daragic:export` is removed, and with it `DaragicExportCommand`, `buildDam`, `damLock`, `damSections`, `damUnsupported` and `damVersion` of `package:dartisan_cli`, deprecated since 1.28.0. A script that calls the command ends with a usage error. The `routes`, `schema` and `models` tools of `dartisan mcp:serve` answer the same questions, and `dartisan route:list --json` writes the routes (#843).
- Breaking: the parameter `onWarning` of `AuthManager` is removed; it was never called since 1.28.0. Remove the argument; `dart fix --apply` does it (#843).
- Breaking: the getter and the setter `AuthState.token` are removed. Read the token from the guard (`Auth.tokenGuard(name).currentAccessToken()`, `Auth.jwtGuard(name).claims()`); a guard of your own keeps its token with `AuthScope.state().setToken(name, token)` and reads it with `tokenOf(name)`. Where assigning null forgot the token of every guard, call `setToken(name, null)` for each guard (#843).
- Breaking: `DistinctRule.distinctKeyDepth` is removed; nothing reads it. Remove what names it (#843).
- Breaking: `mcpRefusedCommands` of `package:dartisan_cli` is removed; use `mcpNeverOffered`, the same set (`dart fix --apply` renames it, except behind an import prefix and in the `show` of an import, which you change by hand). `mcpProductionRefused` is removed; use `mcpProductionOnlyInTerminal`, the set `run_command` goes by, which names more commands (#843).
- Breaking: the client that `dartisan client:flutter` writes has no `Page` any more, the old name of `ApiPage`. After generating it again, write `ApiPage` where your code says `Page` for a page of the API; a `hide Page` on the import of the client can go (#843).
