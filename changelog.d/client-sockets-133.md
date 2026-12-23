### Upgrade notes

- New names in `package:daravel/daravel.dart`: `ClientSockets` and `RawSocketOpener`, with which an engine gives the drivers of MySQL, MariaDB and PostgreSQL their plain TCP connections (experimental, #762). An application with a class of one of these names hides one of the two in its import.
