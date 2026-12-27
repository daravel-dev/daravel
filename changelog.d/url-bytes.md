### Fixed

- A character past ASCII that a client sends in the path or the query without percent-encoding (`?z=é` as UTF-8 bytes) is read as that character, as PHP gives it to Laravel, with both engines. It was read as two (`Ã©`), and a route or a query of that text was not found.
