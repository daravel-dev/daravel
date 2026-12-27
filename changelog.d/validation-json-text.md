### Changed

- Validation: the `json` rule and `Str.isJson` read a text without making its value, so a long one takes about a tenth of the time (890,000 characters in 6 ms, where it took 74). The answer is that of `jsonDecode`.
