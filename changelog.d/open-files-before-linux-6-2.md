### Fixed

- `dart:io` on Linux before 6.2 (Ubuntu 22.04, Debian 12, RHEL 9): a server with several isolates that stopped in a storm could take in none of the clients that were still waiting to be accepted, and they got a reset. It counts its open files first, and the count failed when another isolate closed a connection at that moment, which it took for "no file left". The count costs less than half as much now, too.
