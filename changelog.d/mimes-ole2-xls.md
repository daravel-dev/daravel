### Added

- Uploads: an OLE2 compound file (the container of the binary Office formats) is typed by the streams at the root of its directory, as libmagic types it, so `mimes:xls` takes a legacy Excel workbook as in Laravel. A `Workbook` or `Book` stream makes it `application/vnd.ms-excel` (`xls`), `WordDocument` `application/msword` (`doc`), `PowerPoint Document` `application/vnd.ms-powerpoint` (`ppt`), and an `EncryptedPackage` stream `application/encrypted`; any other OLE2 file, or one whose directory cannot be read, is `application/x-ole-storage`. A stream of an embedded object does not count, and a file without the OLE2 signature is never one of these. The directory is read from the upload when it lies past the first 64 KiB, at most 128 sectors of it and of the DIFAT. `detectMimeType` takes `readAt:` to read past the header it is given.

### Upgrade notes

- An OLE2 upload was `application/octet-stream` (no extension). It now has one of the types above: `mimes:xls`, `mimes:doc` and `mimes:ppt` take these files where they refused them, and `mimetypes:application/octet-stream` no longer takes them. `mimes:xlsx,csv,txt` still refuses a `.xls`.
