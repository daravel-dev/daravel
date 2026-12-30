### Upgrade notes

- `daravel_medialibrary`: `media:clean` leaves directories without a row that it deleted before, and prints each as `Left` with the reason: those with a file written within the last hour (the next run takes them), empty ones, and those that hold more than one file or a directory other than `conversions` and `responsive-images`. A directory whose id has a row on another disk stays without a word, as with Spatie, so what is left of a media that was moved to another disk is deleted by hand.
- `daravel_medialibrary`: a single-file or `onlyKeepLatest` collection always keeps the file that was just added, also when `setOrder` puts it before the others, and of the others the last in order. With `onlyKeepLatest(n)` of more than one, a file that is still being written does not count: the collection may hold one more than `n` until the next file is added.
- `daravel_medialibrary`: `Media.url`, `path` and `toJson` of a media that was not read through its model call `registerMediaConversions` of a new model without attributes, as Spatie does, to know the file name of a conversion. One that needs an attribute may throw then; the name is taken from what is known of the type, as before.
- `daravel_medialibrary`: `MediaLibrary.performConversions`, a `PerformConversionsJob` and `media:regenerate` read the row of the media again, locked, in a short transaction when they record what they made. The conversions that an upload makes itself do not.

### Fixed

- `daravel_medialibrary`: `media:clean` deletes only directories of the media library. On a disk shared with other files it took every directory whose name is a number and no media id: `2024/invoices/` with all in it, and `0007/`.
- `daravel_medialibrary`: `media:clean` leaves the file of an upload whose transaction has not ended. Its row is not to be seen yet, so the file was deleted, and the commit left a media without a file.
- `daravel_medialibrary`: `media:clean` leaves the files of a media whose row names another disk. A Laravel application beside may call the same directory or bucket otherwise, and lost its files.
- `daravel_medialibrary`: a collection with `singleFile()` or `onlyKeepLatest` no longer deletes the file that was just added when `setOrder` puts it before the others. The caller got a media that was gone, and the old file stayed.
- `daravel_medialibrary`: an upload that fails no longer costs an older file in a collection with `onlyKeepLatest(n)`. While it was being written it counted among the newest, so another upload deleted a good file for it. Uploads of a known size that run in another isolate or process still count.
- `daravel_medialibrary`: a file whose media is deleted while it is being written, as by a newer upload to a single-file collection, is deleted too. It stayed on the disk, and nothing knew of it.
- `daravel_medialibrary`: two workers that make different conversions of one media at the same time (a job and `media:regenerate`) both record theirs in `generated_conversions`. The later one wrote what it had read before, so `hasGeneratedConversion` said no for a file that was there, and `availableUrl` gave the original.
- `daravel_medialibrary`: when a conversion fails, or the disk that it is written to, those written before it are recorded. Their files were there and the row said nothing of them.
- `daravel_medialibrary`: conversions of a media that is deleted while they are made leave no files behind.
- `daravel_medialibrary`: a conversion that is defined differently for two collections (PNG for one, JPEG for the other) has the right file name for each. It went by whichever was asked for last, so a PNG could be stored as `.jpg`; and the URL of a PNG conversion ended in `.jpg` in a process that had not yet seen the model.
- `daravel_medialibrary`: `addMediaFromUrl` refuses a `206 Partial Content` that holds only part of the file (`UnreachableUrl`). It did not ask for a part, and stored the part it got as the whole file.
