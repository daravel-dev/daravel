### Fixed

- `daravel_native`: an isolate that closed its last database connection and had nothing more to do could end before everything written to that connection was out, and the server got only the first part of it. The isolate now stays until it is sent. When the other side takes nothing more, that is ten seconds, and two minutes at most.
