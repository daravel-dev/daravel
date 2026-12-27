### Fixed

- A server that starts deletes the temporary uploads that a killed one left behind: the files in `daravel-uploads` of the system's temporary directory that have the framework's own names and that nobody has written to for a day. They stayed until somebody emptied the directory.
