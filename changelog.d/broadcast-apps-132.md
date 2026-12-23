### Fixed

- `ListAppProvider` throws an `ArgumentError` whenever two of its applications have the same id or the same key. Some such lists were accepted, and one of the applications was then not served.

### Upgrade notes

- `withBroadcasting(apps: ListAppProvider([...]))` with an application listed twice, or two with one id or key, now stops the boot: give each its own (`ListAppProvider`).
