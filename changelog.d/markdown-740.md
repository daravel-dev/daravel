### Changed

- `daravel` requires `markdown: ^7.4.0` (was `^7.3.0`).

### Fixed

- Mail: a bare link with a `%` in the text of a Markdown mail (`https://example.test/verify?signature=a%2Bb`) led to an address with the `%` encoded a second time (`a%252Bb`). Buttons, and the line below them that repeats their address, were right.
