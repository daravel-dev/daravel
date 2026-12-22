### Fixed

- A file write to a local disk that fails (`Storage.putStream`, `Storage.put`) always reports why. On Windows the clean-up could fail because the temporary file was still open: its error replaced the first one, and the `.tmp` file stayed. The file is now closed before it is deleted, and the delete is tried again for a moment.
