### Fixed

- `dart:io`: a client that needed more than a second for an answer to a request whose body nobody read (one of more than 256 KiB, one sent in chunks, one that was not there within a second) lost the rest of that answer: over 4 Mbit/s it got 737 KB of 1 MB. It gets all of it now, as long as it goes on reading. One that takes nothing of it for `HTTP_IDLE_TIMEOUT` is disconnected, and after a second while the server stops.
