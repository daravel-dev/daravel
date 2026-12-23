### Changed

- Log viewer: the password in a URL within a text (`pgsql://app:***@db/shop`) is hidden like the values of `LOG_VIEWER_MASK_KEYS`, and an `error`, `message` or `trace` that is an object or a list is shown as JSON.
- Log viewer: the keys of `LOG_VIEWER_MASK_KEYS` are compared as those of `LOG_REDACT`, without case, `-` and `_`: `api_key` covers `X-Api-Key` and `apiKey`.
- Log viewer: lines that start no entry (plain text, a very long stack trace) are shown in parts of 1 MB; before, all of them together were one entry. A page is full at 16 MB of text.

### Fixed

- The log viewer masks the whole value of an `Authorization`, `Cookie` or `Set-Cookie` header in a text, of a value in escaped quotes (JSON inside a string), of a list or an object, and of a value over several lines.
- A search in the log viewer looks at what the viewer shows. It also finds text that the file holds escaped (`caf\u00e9`, `say \"hi\"`).
- The live view of the log viewer shows a line once that is written in several parts, reads on after a line longer than 8 MB, and no longer reads the same bytes again with every check. An offset within a line means the start of that line.
- The live view of the log viewer stops reading a file once its reader is gone; in a file that nobody wrote to it went on.
- A page of the log viewer stops at `LOG_VIEWER_MAX_SCAN_MB` in a file without entries, or with one very long line, too; it read on to the start of the file and held all of it in memory.
- Excel: shared strings are read up to 256 MiB whatever path the workbook gives them.
- Excel: an export whose reader is gone (a download that was cancelled) runs no further query. It read the whole table.
- Excel: an import from a disk that cannot read the file closes and deletes its temporary file.
- Excel: a cut ZIP directory, or an entry past the end of the file, is a `ZipFormatException`, not a `RangeError`.
- Scout on PostgreSQL: a row found by another column whose full text column is `NULL` ranks last; it came first.
- Google: an isolate holds the service account credentials of the 1,000 subjects and scopes used last, not of all it has ever seen.

### Upgrade notes

- Breaking: a search in the log viewer, on the page and in `GET /log-viewer/api/entries` and `/api/tail`, looks at the entry as it is shown, not at the line of the file.
- `ReverseLogReader.page` may return fewer entries than its `limit` with a `next` to go on from, also without a filter. `LogFilter` without a `masker` searches the text of the file as before.
- New public names: `LogFilter.masker`, `Masker.entry`, `ReverseLogReader.maxEntryBytes`, `ReverseLogReader.maxPageBytes`, `ServiceAccountCredentialsCache.maxCredentials`.
