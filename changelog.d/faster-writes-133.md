### Changed

- Writing a model costs less CPU. The SQL of an insert, and of an update or a delete by key, is made once for the same table and columns, and a model that nobody observes no longer goes through its events. The SQL, the events and their order are the same, and what you set on a model right after an unawaited `save()` is still part of it.
