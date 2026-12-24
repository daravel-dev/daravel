### Fixed

- Queue: the unique lock of a push that failed while the lock store was down no longer skips the later dispatches of that id until `uniqueFor` ends. The next one in the same isolate is queued, and the isolate tries the release again for an hour, whenever it pushes a job or its worker looks for one. See [Background work](docs/guide/background.md).
