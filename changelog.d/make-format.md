### Fixed

- Every `dartisan make:*` command writes files that `dart format` leaves alone, whatever the length of the names, with the page width and language version of the project. `make:job PublishPost` wrote a line over 80 columns, so that `dartisan check` and the CI workflow of a new project failed. The output of a stub published to `stubs/` is formatted too, and a `bootstrap/` registry when it was formatted before.
- Getting started: the `dartisan tinker` example runs in a new project. It asked for a column that `users` does not have.
