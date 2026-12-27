### Fixed

- A character past ASCII that a client sends in the path or the query without percent-encoding (`?z=é` as UTF-8 bytes) is read as that character, as PHP gives it to Laravel, by `dart:io` and by the core of the native engine; its `relic` answers such a request with a 400, as before. It was read as two (`Ã©`), and a route or a query of that text was not found.
- `HX-Redirect`, `HX-Location`, `HX-Push-Url`, `HX-Replace-Url`, `Content-Location`, `Refresh` and `X-Inertia-Location` go out percent-encoded where they hold a character past ASCII, as `Location` does. They went out as raw UTF-8, which a browser hands to a script a character a byte, so htmx went to another URL. An `HX-Location` that is JSON stays the same JSON, with such characters escaped (`\u00e9`).
