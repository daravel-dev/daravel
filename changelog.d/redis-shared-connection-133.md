### Fixed

- Redis: a value whose `toString()` (or a `List<int>` of your own whose `length`) sends another Redis command no longer mixes the two up on the connection, where a later caller could get the reply of another one. Texts and bytes are made before the first byte of the command is written, and a pipeline with a value that has no text sends none of its commands.
