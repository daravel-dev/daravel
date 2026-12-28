### Added

- `RouteEntry.returns` takes `raw: true` and `contentType:`, for answers that do not follow `ResourceWrapping`. With `raw: true` the route returns the list or the paginator itself and no resource: the OpenAPI document then has the numbers and URLs of a page beside its `data`, and no `meta`. With `contentType: 'application/vnd.api+json'` it returns a `JsonApiResource`, which always has `data`. `RouteResponse` has `raw` too, and the `routes` tool of the MCP server shows both.

### Changed

- API resources: a key that is there twice, from an entry and a `merge` or `mergeWhen` or from two merges, keeps the value that comes first, as Laravel's array union does. The last one stayed. An entry that `when` leaves out before a merge keeps its key out too.
- `ResourceWrapping.wrap('items')` names the rows of a paginated collection too: `{items, links, meta}`, as `JsonResource::wrap` does in Laravel. They stayed under `data`. The OpenAPI document and the Flutter client that `dartisan client:flutter` writes read the wrapper from `ResourceWrapping` as well; they said `data`, or that there is a wrapper after `ResourceWrapping.disable()`. The client also reads what does not follow the wrapper, a `JsonApiResource` and a paginator returned without a resource, whether or not the route says so.
- `JsonResource.whenLoaded('owner', (owner) => ...)` gives null for a loaded relation that is null, without calling the function, as Laravel does. The function was called with null.
- After `ResourceWrapping.disable()`, a `JsonResource` with `additional` or `withMeta` data is under `data`, `{"data": {...}, "version": 1}`, as in Laravel, also when it has a member `data` itself. That data stood among the item's own members, where one of the same name replaced the item's. A list was under `data` already. The Flutter client reads both, and takes data beside the item that has some of its names (`status`) for what it is, under any wrapper.

### Upgrade notes

- A resource that merges a map and then overrides one of its keys (`merge(base)`, then `'name': ...`) now keeps the merged value: put the entry before the merge, as in Laravel. An application that calls `ResourceWrapping.wrap(...)` gets the rows of a page under that key, so its clients must read them there: write the Flutter client again with `dartisan client:flutter`. A function given to `whenLoaded` that made something of null no longer runs for it.
- In an application with another wrapper than `data`, the OpenAPI document names that wrapper also for a route that returns a `JsonApiResource` or a paginator without a resource, until the route says `contentType: 'application/vnd.api+json'` or `raw: true` in `returns`. `dartisan api:breaking` against an older version names a route that now says `raw: true`, and one whose item has a member of the wrapper's name: their document changed and their answer did not, so accept those findings. A route that puts such an item under `data` by hand gives the schema of the whole body, with `shape: .raw`.
- Breaking: in an application that calls `ResourceWrapping.disable()`, a resource returned with `additional` or `withMeta` data answers `{"data": {"id": 1}, "version": 1}`, where it answered `{"id": 1, "version": 1}`: its clients must read the item under `data`. The OpenAPI document cannot see that data and still shows the bare item, until the route gives the schema of the whole body with `shape: .raw`.

### Fixed

- An item whose schema has a member of the wrapper's name itself (a notification with `data`) has no wrapper in the OpenAPI document, as `JsonResource` answers it, and the Flutter client reads it, also when the schema says that it may be null (`oneOf: [it, {type: null}]`). The document had one, and the client threw. After `ResourceWrapping.disable()` the client also reads an item with a `data` member that its schema, which names others, leaves out.
- Flutter client: a paginator that a route returns without a resource keeps its page numbers and URLs. It was page 1 of 1, without a next page.
- `dartisan api:breaking`: a response that goes from one JSON media type to another (`application/json` to `application/vnd.api+json`) is a `WARNING`, and its fields are compared, since the generated client reads any JSON. It was `BREAKING`, and the fields were not looked at.
