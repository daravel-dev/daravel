### Fixed

- Redis: a value whose `toString()` (or a `List<int>` of your own whose `length`) sends another Redis command no longer mixes the two up on the connection, where a later caller could get the reply of another one. Texts and bytes are made before the first byte of the command is written, and a pipeline with a value that has no text sends none of its commands.
- Redis: a command sends what its arguments were when it was asked for. A list or bytes that the caller changed afterwards were sent as they were by then when the connection was still opening, when the command was sent once more to the new master, or when a script was not known to the server. For this, bytes (`List<int>`) are copied once; texts and numbers are not.
