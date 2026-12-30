### Added

- `ModelQuery` has `selectVectorDistance`, `whereVectorDistanceLessThan` and `orWhereVectorDistanceLessThan`, as the query builder: the guide shows them after a model query, and they did not compile there.

### Fixed

- `withWhereHas`, `whereHasMorph` with its three relatives and `loadMissing` of a model take a typed relation (`User.rels.posts`), as `whereHas` and `load` do. `withWhereHas('posts:id,title')` loads those columns and the keys the relation needs; it threw a `StateError`.
- The errors of a missing `JWT_PUBLIC_KEY` or `JWT_PRIVATE_KEY`, or of one that is no base64, under `JWT_ALGO=EdDSA` say how a pair is made (`Ed25519JwtKey.generate()`). They named a command that does not exist, `dartisan jwt:keygen`.

### Upgrade notes

- `Model.loadMissing()` takes a `List<Object>`, names or typed relations. A model that overrides it with a `List<String>` has to widen the parameter.
