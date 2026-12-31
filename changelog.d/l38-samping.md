### Changed

- JSON:API: with `?include=` of a many-to-many relation, `included` holds an object once when it is the same for several parents, and again only where its content differs (pivot data in `meta` or `attributes`), as Laravel 13.50 writes it. It was repeated for every parent.
- JSON:API: a relation that was loaded only because `?include=` asked for it is no attribute of a resource whose `toArray` is the JSON of its model (`resource.toJson()`), as in Laravel 13.50: the relation is hidden on that model. One that the route loaded itself still shows.
- JSON:API: the `resolver` of a `JsonApiRelationship` may give a `JsonApiResource` or a `JsonApiCollection`; both were written as `null`. The relation of the same name is loaded before the resolver runs, and so is what `?include=` asks for below it, as in Laravel.

### Upgrade notes

- JSON:API: a client that counted on one entry in `included` for each parent of a many-to-many relation finds the shared objects once; the `relationships` of each parent name them as before.
