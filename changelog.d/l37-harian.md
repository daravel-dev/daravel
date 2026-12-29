### Upgrade notes

- `migrate:rollback` and `migrate:reset` leave the `notifications` table when it has rows, and say so with the statement that drops it. They dropped it with everything in it. `migrate:refresh` therefore keeps the notifications too; `migrate:fresh` drops every table, as before.

### Fixed

- Rolling back `CreateNotificationsTable()` dropped a `notifications` table that Laravel had made, with every notification in it: the migration leaves such a table as it is when it runs, and its rollback did not ask whose the table was. Now the rollback drops the table only when it is empty.
