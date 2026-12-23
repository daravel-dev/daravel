### Upgrade notes

- New names in `package:daravel/daravel.dart`: `ClientSockets` and `RawSocketOpener`, with which an engine gives the clients of MySQL, MariaDB, PostgreSQL and Redis their plain TCP connections (experimental, #762). An application with a class of one of these names hides one of the two in its import.
