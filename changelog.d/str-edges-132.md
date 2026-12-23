### Fixed

- `Str.trimChars` and the separator of `Str.slug` take each character for itself: a `-` between two others was a range (`Str.trimChars('abc-xyz', 'a-z')` answered an empty string). `Str.trimChars` is linear in the length of the value.
- `Str.limit`, `mask`, `padLeft`, `padRight` and `padBoth` keep an emoji whole; `mask` and the `pad` methods count it as one character, as Laravel does. `Str.words` with a count below 1 answers the `end`, where it threw.
