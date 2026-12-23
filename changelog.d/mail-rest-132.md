### Fixed

- `Mail.to(...).cc(user)` and `.bcc(user)` take a model with an `email`, or a list of them, as the guide says; they threw an `ArgumentError`.
- SMTP: `MAIL_TIMEOUT` covers the whole reply of a step, not each part of it, and a reply of more than 64 KiB is refused. A server that went on sending without ending its reply held the send, and its job, without a limit in time or memory.
