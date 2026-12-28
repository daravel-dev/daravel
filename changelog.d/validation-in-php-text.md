### Upgrade notes

- `in` takes a boolean and a whole number written with a point by the text PHP gives them, as Laravel does: `in:1,0` takes `true`, and `in:1` a JSON `1.0`. They were refused. It refuses nothing that it took before.

### Fixed

- `in` compares the text PHP writes for a value, also for the elements beside `array`: `boolean|in:1,0` takes `true`, and `in:1` takes a JSON `1.0`. The JSON schema of `boolean|in:1` has `true`.
- The Flutter client that `dartisan client:flutter` writes checks `in` and `not_in` as the server does before it sends. Beside `array` it is about each element: the client refused every list under `array|in:admin,editor`, and the input class had a `String` for the field, which is `Object?` now, as with `array` alone. `not_in` looks at each element of a list, which it let through, and at a number however it is written (`00` under `not_in:0`). A number with a point has the 14 digits that PHP writes (`0.1 + 0.2` is `0.3`). A text that PHP does not read as a number (`0x1A`, `NaN`) fails `numeric` on the device too, and after a failed `required` no other message of the field follows, as in the 422.
