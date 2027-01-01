### Fixed

- `Storage.append` on a disk that fills up leaves the file as it was. A part of the new entry stayed in it, and the next one came behind that part.
