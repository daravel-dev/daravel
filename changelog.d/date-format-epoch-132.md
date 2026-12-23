### Fixed

- `date_format:U.u` (and `U.v`) accepts a Unix time with its fraction, `1700000000.123456`, as Laravel does.
- `date_format` compares two numbers as numbers, as Laravel does: `1700000000.5` passes `U.u`, and `5` passes `d`.
