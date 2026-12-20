### Added

- Models in folders: every `models` folder under `lib/app` holds models, `lib/app/models` and its subfolders as well as the folder of a module (`lib/app/billing/models`). `make:model Billing/Invoice` writes `lib/app/models/billing/invoice.dart`, as Laravel's `make:model Billing/Invoice` writes `app/Models/Billing/Invoice.php`, and `make:model Payment --path=lib/app/billing/models` writes into a module's folder; either way the model goes into `bootstrap/models.dart` and the models barrel by its path. `model:sync` (`--reset-regions` too) syncs every models folder and imports a typed id from another folder relative to the file. The registry check of `dartisan lint` wants each model of every models folder in `bootstrap/models.dart` by its path, and each job of a module's `jobs` folder (`lib/app/billing/jobs`) in `bootstrap/jobs.dart`. `string_column_name` and `prefer_sql_identifier` read the models of every models folder, in `dartisan lint` and in the editor. The other generators find a model wherever it is (`make:policy InvoicePolicy --model=Invoice`, `make:job --model=Billing/Invoice`) (#480).
- `daravel_lints`: `inAppFolder(path, folder)` and `appFolderFiles(root, folder)`, the files of every `models` (or `jobs`) folder under `lib/app`. `dartisan_cli`: `ProjectPaths.modelFiles()`, `Generator.findModel` and `Generator.modelPath`, `Naming.baseName`, the `path:` of `Generator.model`, the `from:` of `addModelImports` and the `files:` of `resetModelRegions` (#480).
- Built-in stubs import a model with a new placeholder, `{{ modelImport }}` (`package:app/app/billing/models/invoice.dart`); `{{ modelFile }}` stays, the model's path from `lib/app/models` (#480).

### Changed

- The registry check names a file by its path in its message (`lib/app/jobs/orphan.dart is not imported by bootstrap/jobs.dart`), as before for a file directly in its folder. A model in a subfolder of `lib/app/models`, or in a module's `models` folder, that `bootstrap/models.dart` does not import is now reported, where it was not seen before (#480).

### Upgrade notes

- A project's own stubs (`stubs/*.stub`) that import a model as `package:{{ package }}/app/models/{{ modelFile }}.dart` keep working for a model of `lib/app/models`; for a model of a module folder, write `import '{{ modelImport }}';` instead (#480).
- `dartisan lint` may report models it did not see before: a model in a subfolder of `lib/app/models` or in a module's `models` folder that `bootstrap/models.dart` does not list. Add it to the registry, as `make:model` does (#480).
