### Added

- Experimental: Daravel's own native core in `daravel_native`, chosen with `HTTP_NATIVE_BACKEND=core` beside `DARAVEL_ENGINE=native`; `relic` stays the default of that engine, and `dart:io` that of Daravel. It reads and writes HTTP/1.1, WebSockets included, carries the plain connections of the MySQL, MariaDB, PostgreSQL and Redis clients on the same event loop, and writes the plain columns of models into the JSON of a response. Where a build has no library of it, the server warns once and serves with `dart:io`. A worker isolate that is lost is replaced alone on it, as on `dart:io`; on `relic` it ends the server.
- On Daravel's own native core (Linux), a new server of the same user can take over a port while the old one still serves on it. A server that starts on a port another one serves on logs a warning with the port.
- `ServerTransportInfo.closesWithIsolate` (experimental, `false` by default): a `ServerTransport` says with it that an isolate that ends takes its part of the server with it, so that the supervisor replaces that isolate instead of ending the server.

### Upgrade notes

- With `HTTP_NATIVE_BACKEND=core` only: the core answers `400` to requests that `dart:io` serves and that two readers could understand otherwise: no `Host` on HTTP/1.1, a field continued on the next line, lines that end with LF alone, control characters in the chunks of a body, a whole URL as the target whose host is not `Host`. It disconnects a client that takes nothing of its answer for `HTTP_NATIVE_SEND_TIMEOUT` (60 seconds). A request that asks for an upgrade the route does not make keeps its body, and the connection goes on after it, as after `keep-alive` on HTTP/1.0. "Daravel's own core" on the guide's page Deployment lists what else differs from `dart:io`.
- New public names in `package:daravel/daravel.dart`: `JsonCells`, `JsonCell`, `JsonCellForm` and `ServerTransportUpgradable` (experimental). An application that imports a class of one of these names from another package names the one it means with `hide` or a prefix.
- New public name in `package:daravel_native/daravel_native.dart`: `nativeTransport`.
