### Changed

- `alpha`, `alpha_num` and `alpha_dash` check a value of any length. `date` and the rules that compare dates refuse a text of more than 1,048,576 characters, and `active_url` a host of more than 253, the most DNS can hold.

### Fixed

- A value of millions of characters no longer ends the request with a 500 (`Stack Overflow`) in `alpha`, `alpha_num`, `alpha_dash`, `date`, the rules that compare dates, and `active_url`, nor costs the process 64 MiB of memory each time. Only an application with a raised body limit receives such values.
- `regex` and `not_regex` fail (422) for a value too long for the regular expression engine, where they ended the request with a 500. The engine gives up at about 4,200,000 characters for a simple pattern, and before 1,000,000, so within the default limit of 1 MiB, for one with several capturing groups inside a repeat, such as `^(?:([a-z])(-)?(_)?)+$`. Each time costs the process about 64 MiB that it does not get back, as before; a warning in the log says so. Put `bail` and a `max` before such a rule.
