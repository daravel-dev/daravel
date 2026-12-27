### Changed

- Validation: the `json` rule and `Str.isJson` read a text without making its value, which takes about half the time for a long one (890,000 characters in 9 ms, where it took 17) and a quarter for one of 9,000. They answer as `decodeUntrustedJsonText` reads.
