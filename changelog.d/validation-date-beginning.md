### Changed

- Validation: a text that begins as no date can, such as the name of the field in `after:start`, is told from one by its first character, so `date` refuses "not a date" in under 1 µs, where it took 10, and `after:start` takes about a third less time.
