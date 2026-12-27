### Fixed

- The temporary file of an upload is in a directory of its own, `daravel-upload-…` in the system's temporary directory, which goes with it; on Linux and macOS only the user of the server can enter it. All servers of a machine wrote their uploads to one, `daravel-uploads`: those of a second application that runs under another user failed.
