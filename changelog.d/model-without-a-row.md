### Fixed

- `update()` and `updateQuietly()` of a model that does not exist, never saved or deleted, return `false` and write nothing, as Laravel's do. They inserted it: `await post.delete(); await post.update({...})` brought the row back.
- `refresh()` of a model that does not exist gives it back as it is, as Laravel's does, instead of a `ModelNotFoundException`. A model that exists and whose row is gone still throws one.

### Upgrade notes

- Code that made a row with `update()` of a new model (`Post.definition.newInstance().update({...})`) makes none any more and gets `false`: use `create({...})`, or `fill({...})` and `save()`. Code that caught the `ModelNotFoundException` of `refresh()` to learn that it had deleted the model itself asks `model.exists`.
