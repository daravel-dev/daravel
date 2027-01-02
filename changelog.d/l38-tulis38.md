### Fixed

- Models: `save()` of a model that was read without its key, and that had nothing to write when it was called, succeeds without writing also when a value is set before it has ended: that value stays to be saved. It threw a `MissingAttributeException`. With something to write at the call it throws as before, and so it does for what a listener of that save sets.
