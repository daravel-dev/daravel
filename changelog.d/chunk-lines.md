### Fixed

- `dart:io`: a chunked request body whose lines have not the form of RFC 9112 (§7.1) ends its connection, as on the native core: a line that a LF alone ends, one without a size, a control character in an extension, a second CR at the end, a line over 1 KB.

### Upgrade notes

- A client that writes its chunks by hand with LF instead of CRLF gets its connection closed on `dart:io`, as it does on the native engines.
