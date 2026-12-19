### Added

- `dartisan build --include <path>` (repeatable, #454) copies the files the server reads at run time (`public/`, raw SQL, Lua scripts, ...) into the bundle at the same relative path, so a deploy no longer needs its own copy step after the build. Paths are checked before the compile: absolute and drive paths (`C:public`), paths outside the project (also through a symbolic link), `bin/` and `lib/` (the bundle's own, in any case), `.env` files and a path that holds or lies in the build output are refused, and a missing path fails the build. Inside an included directory `.env` files are skipped and symbolic links are not copied (the build lists them; `storage:link` creates `public/storage` on the server); what an earlier build put at an included path is replaced. A project with a `public/` directory that is not included is reminded once per build. Guide: [Deployment](docs/guide/deployment.md#2-native-bundle-compilation).

### Upgrade notes

- New public functions `bundleIncludeErrors`, `copyBundleIncludes` and `bundleIncludeHint` in `package:dartisan_cli` (an application function of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours).
