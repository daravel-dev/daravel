### Fixed
- On Windows, `deleteDirectory()` of a local disk refuses a name that ends with a dot or a space: Windows drops them, so that `reports.` was the directory `reports`, and `...` the disk itself.
