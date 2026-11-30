### Fixed

- `Model.makeVisible` (and `ModelCollection.makeVisible`) on a model without a `visible` list showed only the attributes it named and dropped every other one from `toJson`: `user.makeVisible(['password'])` gave `{password: ...}` alone (#508). As Eloquent's `makeVisible`, the attributes are now only taken out of what is hidden, and join the `visible` list only when the model has one; a model with a `visible` list is unchanged. Held by a golden of 936 rows recorded from Laravel 13.44.1 (Laravel 12.74.0 gives the same rows): the keys of `toArray()` for combinations of `$hidden`, `$visible`, `makeVisible` and `makeHidden`, with an appended accessor and two loaded relations, one with a camelCase name (`tool/conformance/laravel_model_visibility.php` writes it; the test reads the file and needs no PHP). `main` differed in 90 of them, all of this kind.

### Upgrade notes

- A response that used `makeVisible` on a model without a `visible` list now holds every attribute the model normally shows, plus the ones named; it held only the ones named. Code that relied on that to return a short list of fields must name what to leave out (`makeHidden`) or build the map itself. With `daravel_teorion`, a request's `visibles[]=name` likewise adds the attribute to what is shown instead of replacing it, as `laravel-teorion` does (it calls Eloquent's `makeVisible`).
