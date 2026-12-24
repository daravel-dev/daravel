### Fixed

- MySQL and MariaDB: a `DB.transaction` inside another works after its body has caught a duplicate key and then changed the schema at once. It failed with "SAVEPOINT daravel_sp_2 does not exist" (1305), since the driver took any error for one at which the server may have rolled back. After another error it still does.
