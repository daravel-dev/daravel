### Fixed

- On `dart:io`, a request with a header name that begins with a character no name may hold (a space, a colon, a bracket) ends its connection without an answer, as one with such a character further on in the name does. It was served, with a header of that name.
