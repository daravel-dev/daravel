### Upgrade notes

- `sync`, `syncWithoutDetaching` and `toggle` of a many-to-many take the text of a whole number for that number, as Laravel does. Where an application gave them ids as text, `sync(['1'])` now leaves the row of `1` alone and `toggle(['1'])` detaches it, and `attached` has numbers for a related model that counts its keys.

### Fixed

- Many-to-many: `sync` and `toggle` with ids as text, from a form or as the keys of a map in JSON, took them for other ids than the numbers in the pivot table. `sync(['1', '2'])` deleted the rows of 1 and 2 and wrote new ones, so their other columns and `created_at` were lost, and `syncWithoutDetaching(['1'])` and `toggle(['1'])` wrote a second row. `'1'` is the id `1` now, as in Laravel.
