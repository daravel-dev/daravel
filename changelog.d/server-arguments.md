### Added

- `Application.serveWith` takes `arguments`, those of the program: with any, nothing is served, a message says that the settings come from the environment, and the exit code is 64. The `bin/server.dart` of a new project passes its own, so `bin/server --port=8080` no longer listens on another port without a word.

### Upgrade notes

- To have an application's own compiled server refuse arguments, write `Application.serveWith(createApp, arguments: args)` in its `bin/server.dart`. Look first at what starts it: a unit file or a container that passes an argument, ignored until now, then no longer starts.
