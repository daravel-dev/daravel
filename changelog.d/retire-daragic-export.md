### Changed

- `dartisan daragic:export` is deprecated and no longer listed by `dartisan list` or the help: the `daragic` generator it was written for is retired, and a Laravel application is brought over with the MCP workflow instead (`dartisan mcp:install` and `dartisan mcp:serve`, `dartisan adopt`, `dartisan route:diff`, `withUpstream`). The command still runs, writes the same files, and prints one warning line to standard error; it is removed in 2.0.0. In the guide, "Migrating from Laravel" describes the MCP workflow in place of the application model.

### Upgrade notes

- `DaragicExportCommand`, `buildDam`, `damLock`, `damSections`, `damUnsupported` and `damVersion` in `package:dartisan_cli` are deprecated, to be removed in 2.0.0. A script that calls `dartisan daragic:export` keeps working and now gets a warning on standard error; to migrate from Laravel, see "Migrating from Laravel" in the guide.
