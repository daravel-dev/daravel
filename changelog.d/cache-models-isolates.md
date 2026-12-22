### Fixed

- A model, a `ModelCollection` or a page of models can be put in the `process` cache store of a server with several isolates, both the default since this release: `Cache.remember('posts', ttl, () => Post.definition.query().get())` threw an `ArgumentError` ("object is unsendable"), because a model held the `DatabaseManager` it was loaded through. A model now crosses to another isolate without it and uses the database of that isolate; in the isolate that loaded it nothing changes.
