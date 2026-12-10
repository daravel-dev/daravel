### Fixed

- `dartisan new` writes every Dart file of the `api` and `minimal` templates as `dart format` lays it out, so the format step of the CI workflow it writes (`dart format --output=none --set-exit-if-changed .`) passes on a new project: five files of a new `api` project and two of a new `minimal` project were changed by it (the user model, the database seeder and three tests). A project created before is put right with `dart format .`.
- `dartisan make:model` writes the `casts:` map of a new model on one line, as `dart format` lays it out.
