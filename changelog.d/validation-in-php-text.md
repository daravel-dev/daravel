### Upgrade notes

- `in` takes a boolean and a whole number written with a point by the text PHP gives them, as Laravel does: `in:1,0` takes `true`, and `in:1` a JSON `1.0`. They were refused. It refuses nothing that it took before.

### Fixed

- `in` compares the text PHP writes for a value, also for the elements beside `array`: `boolean|in:1,0` takes `true`, and `in:1` takes a JSON `1.0`. The JSON schema of `boolean|in:1` has `true`, and the Flutter client that `dartisan client:flutter` writes checks the same as the server.
