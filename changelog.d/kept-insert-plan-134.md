### Changed

- PostgreSQL: a plain write that comes again keeps one plan for any values; since 1.33 the server planned each run anew. That is an `INSERT` of values, and an `UPDATE` or `DELETE` whose only condition is the primary key, as the query builder and the models write them, outside a transaction. An insert into a table with a foreign key cost the server a third less CPU in our test with all data in memory (53 instead of 81 µs), and a fifth less where each commit waits for a disk. A `plan_cache_mode` of the role or the database stays. See [Database](docs/guide/database.md#what-a-connection-keeps).

### Fixed

- PostgreSQL: a kept statement that the server refused as stale is not prepared and sent again once its time is up. When the refusal was read late, after the query timeout and before its timer ran, the statement ran all the same, once and late.

### Upgrade notes

- PostgreSQL: the queries of a trigger that such a write sets off run under `plan_cache_mode = auto` again, the default of PostgreSQL, and no longer under `force_custom_plan` as in 1.33. A trigger function that needs a plan for each value takes the setting itself: `ALTER FUNCTION my_trigger() SET plan_cache_mode = force_custom_plan`. One that reads the setting and puts it back with `set_config(..., false)` leaves the session at `auto`; use that clause or `SET LOCAL`. The log of the server and `pg_stat_statements` show a `set_config` in front of each such write.
