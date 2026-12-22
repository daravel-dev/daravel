### Fixed

- Horizon ends the PostgreSQL sessions of a killed worker also when the connection's `applicationName` or name contains `,`, `;` or `=`. They stayed open before, with their locks, until the server noticed.
