### Fixed

- `dartisan client:flutter`: `validate()` of an input with a required file field always failed with the file's `required` message, because it checked `toJson()`, which leaves the files out of the body; it now checks each file field's `http.MultipartFile`. `min`, `max`, `between` and `size` on a file field count kilobytes, as on the server, with its "kilobytes" message, instead of always failing with the "characters" message. Regenerate the client to get the fix (#347).
- `dartisan client:flutter`: an input with an optional file field now compiles under the generated `pubspec.yaml`, which allows Dart 3.6: its `files` getter used null-aware elements (`?doc`), which need Dart 3.8, and now uses `if (doc case final doc?) doc` (#347).
