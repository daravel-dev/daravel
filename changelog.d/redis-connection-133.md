### Changed

- Redis: a command costs less CPU, about 40 % less when it is alone and 65 % less when many are sent at once (measured on one core): one timer watches the time limits of all commands of a connection, commands are written into one buffer, a reply is read in one pass, and commands of concurrent requests leave in one write while replies are on their way. Nothing changes in what is sent or stored.
- Redis: a plain connection comes from `ClientSockets`, so that an engine with sockets of its own can serve it. TLS stays with `dart:io`.

### Upgrade notes

- New names in `package:daravel/daravel.dart`: `ClientSockets` and `RawSocketOpener`, which say who opens the plain TCP connections of a client; `daravel_redis` asks them (experimental, #762). An application with a class of one of these names hides one of the two in its import.

### Fixed

- Redis: a reply that came while the isolate was busy for longer than `REDIS_COMMAND_TIMEOUT` is read, where the connection was given up with every command on it.
- Redis: a long reply that arrives in many pieces is read once, not again from its start with each piece.
- Redis: a reply whose text does not end where its length says ends the connection, since what follows could be taken for the replies of other commands.
