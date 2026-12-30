### Upgrade notes

- `daravel_medialibrary`: `media:clean` leaves directories without a row that it deleted before, and prints each as `Left` with the reason: those with a file written within the last hour (the next run takes them), empty ones, and those that hold more than one file or a directory other than `conversions` and `responsive-images`. A directory whose id has a row on another disk stays without a word, as with Spatie, so what is left of a media that was moved to another disk is deleted by hand.

### Fixed

- `daravel_medialibrary`: `media:clean` deletes only directories of the media library. On a disk shared with other files it took every directory whose name is a number and no media id: `2024/invoices/` with all in it, and `0007/`.
- `daravel_medialibrary`: `media:clean` leaves the file of an upload whose transaction has not ended. Its row is not to be seen yet, so the file was deleted, and the commit left a media without a file.
- `daravel_medialibrary`: `media:clean` leaves the files of a media whose row names another disk. A Laravel application beside may call the same directory or bucket otherwise, and lost its files.
