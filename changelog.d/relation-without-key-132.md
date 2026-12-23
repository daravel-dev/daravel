### Fixed

- The relation query of a model without a key (not saved yet, or its local or foreign key is `NULL`) holds no row, for every relation. It asked for the rows whose own key `IS NULL`, so `User().relatedQuery('posts').delete()` deleted the posts of nobody, and `detach`, `sync`, `toggle` and `updateExistingPivot` reached such pivot rows. Eager loading was right.

### Upgrade notes

- Breaking: `relatedQuery` on a model without a key no longer finds the rows whose foreign key is `NULL`. Code that listed them that way (`Category().relatedQuery('children')` for the root categories) asks for them: `Category.query().whereNull('parent_id')`.
