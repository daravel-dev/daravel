### Fixed

- Validation: beside an exclude rule (`exclude_if`, `exclude_with`, …) the time and memory of `distinct` and `in_array` grow with the number of elements, no longer with its square. They read every value again after each element that was left out; 1.34.0 had mended the exclude rules alone.
- Broadcasting: a channel callback whose answer is an empty `Set`, or any other empty `Iterable`, such as what `memberships.where(…)` gives when nothing matches, admits nobody, as an empty list does since 1.34.0: the next pattern that matches is asked. Return `true`, or the public details of the user, to admit.
- `daravel_permission`: the query in the notes of 1.34.0 finds the rows of deleted users whose key nobody has now. It cannot find a row whose key has come back already, for nothing in the table tells it from a role that was given on purpose: go through the users who hold a role that matters. In MySQL and MariaDB a backslash in a text is written twice: `'App\\Models\\User'`.
