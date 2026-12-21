### Fixed

- `make:model` reports a class name another model file declares as a problem of the name, not of `--path` (it printed `--path: ...` even without a `--path`), and only a model class (`class Invoice extends Model`, as `model:sync` and `dartisan lint` read it) counts: a class of that name that is not a model, such as a DTO in a models folder, no longer refuses the model (#925).
