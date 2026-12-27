### Fixed

- A server that starts deletes the temporary uploads that a killed one left behind: the files with the framework's own names in the directories `daravel-upload-…` of the system's temporary directory, and in `daravel-uploads` of earlier versions, that nobody has written to for a day. They stayed until somebody deleted them.
