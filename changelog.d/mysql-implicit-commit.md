### Fixed

- MySQL and MariaDB: a `DB.transaction` inside a migration, or inside another `DB.transaction`, failed after a `CREATE`, `ALTER` or `DROP` with `SAVEPOINT daravel_sp_2 does not exist` (1305), and so did `firstOrCreate` there. The table stayed and the migration was not recorded, so the next `migrate` failed too. These statements commit the transaction around them; the nested one opens it again now. One that has committed that way itself and then fails cannot roll back: the transaction around it ends with an error, as before.
