### Added

- `Response.pdf(bytes, filename: ..., inline: ...)` serves a PDF made for the request as `application/pdf`: shown by the browser, or downloaded with `inline: false`, under the name `contentDisposition` writes. A new guide page, PDF, shows three ways to make one (`package:pdf` on a worker isolate, a view printed by headless Chrome, a view printed by Gotenberg), how to store and mail it, and how to keep a document whose hash is recorded (#346).
