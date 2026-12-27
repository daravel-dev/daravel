### Changed

- `daravel_permission`: a model that has an alias in `Relation.morphMap()` has its roles and permissions stored under that alias in `model_type`, as Laravel stores them, instead of under its class. What is stored under the class is still read, and taken away with the rest. `permission:assign` and `permission:revoke` take the class or the alias as `--model`.

### Upgrade notes

- `daravel_permission`: an application with a morph map now finds the rows that Laravel wrote under the alias of a model: roles and permissions that had no effect in Daravel until now have one. New rows carry the alias, which an older version of Daravel on the same tables does not read. With `Relation.enforceMorphMap`, giving a role or a permission to a model without an alias throws, as in Laravel.
