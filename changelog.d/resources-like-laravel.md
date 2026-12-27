### Changed

- API resources: a key that is there twice, from an entry and a `merge` or `mergeWhen` or from two merges, keeps the value that comes first, as Laravel's array union does. The last one stayed. An entry that `when` leaves out before a merge keeps its key out too.
- `ResourceWrapping.wrap('items')` names the rows of a paginated collection too: `{items, links, meta}`, as `JsonResource::wrap` does in Laravel. They stayed under `data`. The OpenAPI document and the Flutter client that `dartisan client:flutter` writes read the wrapper from `ResourceWrapping` as well, for every shape of `returns`; they said `data`, or that there is a wrapper after `ResourceWrapping.disable()`.
- `JsonResource.whenLoaded('owner', (owner) => ...)` gives null for a loaded relation that is null, without calling the function, as Laravel does. The function was called with null.

### Upgrade notes

- A resource that merges a map and then overrides one of its keys (`merge(base)`, then `'name': ...`) now keeps the merged value: put the entry before the merge, as in Laravel. An application that calls `ResourceWrapping.wrap(...)` gets the rows of a page under that key, so its clients must read them there: write the Flutter client again with `dartisan client:flutter`. A function given to `whenLoaded` that made something of null no longer runs for it.
