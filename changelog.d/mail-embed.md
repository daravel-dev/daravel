### Added

- Mail: `Mailable.embed(MailAttachment.file(path))`, called in `content()`, puts an image in the message and gives the `cid:` address that shows it, in HTML and in markdown (Laravel's `$message->embed()`). The HTML and its images go out as `multipart/related`, also from the queue.

### Upgrade notes

- Breaking: a `Mailable` of yours that has a member named `embed` with another signature no longer compiles, since `Mailable` has a method of that name now. Rename yours.
