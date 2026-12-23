### Fixed

- `chunkById` and `cursorPaginate` over a union give each row once. The bound of the next page held for the first query of the union only, so the rows of the others came again on every page, and `chunkById` did not end. The union is read as a derived table now, so MySQL and MariaDB refuse one that selects two columns of one name.
