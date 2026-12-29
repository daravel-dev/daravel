### Fixed

- `daravel_native`: an isolate that closed its last database connection and had nothing more to do could end before everything written to that connection was out, and the server got only the first part of it. The isolate now stays until it is sent. When the other side takes nothing more, that is ten seconds, and two minutes at most.
- `daravel_native`: the time limit of a connection to a database or Redis is one for all of it. A name with several addresses could be tried at the next one after the time was over, a Unix socket whose queue was full was asked once more, and the time of an attempt began only when a busy isolate came to send it.
- `daravel_native`: when the native core failed and the log threw as it was told, the isolate did not recover: its connections were never ended, and its server did not listen again. The message goes to stderr then, and the recovery goes on.
- `daravel_native`: a database port over 65535 connected to another port, that of its lower 16 bits (95536 to 30000). It is an error now, as on `dart:io`.
- `daravel_native`: a server that shares its port with another process says so as it starts. When the logger could not be made at that moment, the start failed, though the server went on taking connections that nobody answered. It says so on stderr then, and serves.
